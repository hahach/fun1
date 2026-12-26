import Foundation
import NIOCore
import NIOPosix

/// dsh 的流式接口：一条 WebSocket 上多路复用多个逻辑流。
///
/// 帧格式（来源：`@deepseek-ai/dsh-api-gateway` 的 `RemoteStreamMuxClient`）：
/// 上行 `{type:"open",streamId,endpoint,payload}` / `{type:"item"…}` / `{type:"end"…}` / `{type:"cancel"…}`；
/// 下行 `{type:"item",streamId,value}` / `{type:"end",streamId}` / `{type:"error",streamId,error{code,message,details}}`。
public final class DshMux: @unchecked Sendable {
    public enum MuxError: Error, Equatable {
        case remote(code: String, message: String)
        case malformedFrame
        case closed
        /// 某条流的待消费缓冲超过上限：不静默丢帧，断开连接让上层重连。
        case bufferOverflow
    }

    private let host: String
    private let port: Int
    private var credentials: DshCredentials
    private var ws: WebSocketClient
    private let lock = NSLock()
    /// 流表项：记录开流时的连接代次与 WebSocketClient。
    /// 旧连接的 reader 晚一拍收尾时只能清掉自己代次的流。
    private struct StreamEntry {
        let generation: Int
        let client: WebSocketClient
        let continuation: AsyncThrowingStream<Any, Error>.Continuation
    }
    private var streams: [String: StreamEntry] = [:]
    /// 已登记的 open 帧发送任务，按 streamId 索引。
    /// cancel 帧必须等同一 streamId 的 open 帧发完再发：否则服务端可能先收到 cancel、
    /// 后收到 open，为一个已放弃的流建通道并持续推帧。
    private var opening: [String: Task<Void, Never>] = [:]
    /// 与 `opening` 一一对应的登记令牌。`Task` 没有同一性比较 API，
    /// 用令牌判断表里那条还是不是自己登记的（旧任务收尾不得删掉后来登记的项）。
    private var openingTokens: [String: UUID] = [:]
    private var reader: Task<Void, Never>?
    /// 最后一次收到任何帧（含 Ping/Pong）的时刻。
    private var lastActivity = Date()
    private var watchdog: Task<Void, Never>?
    /// 主动关闭中：reader 结束不算"意外断开"。
    private var closing = false
    /// 连接代次：每次 connect 自增。旧连接的 reader 在重建后才收尾时，
    /// 不能再报"意外断开"——否则会触发一次多余的重连。
    private var generation = 0

    /// 多久没有任何帧就判死。服务端每 2 秒发一次 WebSocket Ping，
    /// 正常连接不可能这么久一帧都没有（见 docs/dsh-research/session/dsh-mux-liveness-and-reconnect.md）。
    public var silenceTimeout: TimeInterval = 15
    /// 握手等待上限（秒）；对端只接 TCP 不回 HTTP 响应时不能把 refresh 挂死。
    public var handshakeTimeout: TimeInterval = 10
    /// 静默超时：长流多半已半死，上层据此安排重连。
    public var onSilence: (@Sendable () -> Void)?
    /// 非主动关闭的断开（对端 close / 读错误）：上层据此安排重连。
    public var onLost: (@Sendable (String) -> Void)?

    private let group: EventLoopGroup

    /// 每条逻辑流最多积压的待消费 item 数。满时失败该流并断开整条连接。
    static let maxBufferedItems = 128

    public init(host: String = "127.0.0.1", port: Int, credentials: DshCredentials, group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.host = host
        self.port = port
        self.credentials = credentials
        self.group = group
        self.ws = WebSocketClient(group: group)
    }

    public func connect() async throws {
        try Task.checkCancellation()
        // 每次连接用新的 WebSocketClient：它的入站流在 close 后就结束了，
        // 复用会让重建后的流永远收不到消息。
        let client = WebSocketClient(group: group)
        client.handshakeTimeout = handshakeTimeout
        lock.lock()
        ws = client
        closing = false
        lastActivity = Date()
        generation += 1
        let gen = generation
        let previousReader = reader
        let currentCredentials = credentials
        lock.unlock()
        previousReader?.cancel()
        client.onActivity = { [weak self] in self?.touch() }
        do {
            try await client.connect(.init(
                host: host,
                port: port,
                path: "/api/remote.mux",
                cookie: "\(currentCredentials.cookieName)=\(currentCredentials.cookieValue)"
            ))
        } catch {
            await client.close()
            lock.lock()
            let stale = closing || generation != gen
            lock.unlock()
            if stale { throw MuxError.closed }
            throw error
        }
        // await 期间可能已被 close() 或被新的 connect() 换代：过期就关掉刚建的
        // client 并抛错，不能把 reader/watchdog 装到一条已关闭的连接上。
        lock.lock()
        guard !closing, generation == gen else {
            lock.unlock()
            await client.close()
            throw MuxError.closed
        }
        let readerTask = Task { [weak self] in
            guard let self else { return }
            if ProcessInfo.processInfo.environment["DSH_DEBUG"] != nil {
                FileHandle.standardError.write(Data("mux reader started\n".utf8))
            }
            do {
                // 只读本次连接的入站流：ws 属性在重连后已指向新连接。
                for try await text in client.incoming { self.dispatch(text) }
            } catch {
                self.failAll(error, generation: gen)
                self.noteLost("\(error)", generation: gen)
                return
            }
            self.failAll(MuxError.closed, generation: gen)
            self.noteLost("连接已关闭", generation: gen)
        }
        reader = readerTask
        lock.unlock()
        startWatchdog(generation: gen)
    }

    public func open(endpoint: String, payload: Any = ["args": [String: Any]()]) throws -> AsyncThrowingStream<Any, Error> {
        let streamId = UUID().uuidString
        var captured: AsyncThrowingStream<Any, Error>.Continuation!
        let stream = AsyncThrowingStream<Any, Error>(bufferingPolicy: .bufferingOldest(Self.maxBufferedItems)) { continuation in
            captured = continuation
            // 消费侧取消（离开会话页、迭代 Task 结束）时通知 dsh 停流并清表；
            // 服务端的 end/error 与断线 failAll 走 .finished，不补发 cancel。
            continuation.onTermination = { [weak self] termination in
                guard let self else { return }
                guard case .cancelled = termination else {
                    self.lock.lock()
                    self.streams.removeValue(forKey: streamId)
                    self.lock.unlock()
                    return
                }
                // 这里流已经终止，只清表并发 cancel 帧，不再回头 finish 自己。
                self.cancel(streamId: streamId, finishContinuation: false)
            }
        }
        let frame: [String: Any] = ["type": "open", "streamId": streamId, "endpoint": endpoint, "payload": payload]
        if ProcessInfo.processInfo.environment["DSH_DEBUG"] != nil {
            FileHandle.standardError.write(Data("mux-> \(Self.encode(frame))\n".utf8))
        }
        let text = Self.encode(frame)
        let token = UUID()
        // 起 Task 与登记在同一把锁内完成：发送任务可能在登记之前就收尾，
        // 那样它的清理项会留在表里再也没人摘。
        lock.lock()
        let gen = generation
        let client = ws
        streams[streamId] = StreamEntry(generation: gen, client: client, continuation: captured)
        let sendTask: Task<Void, Never> = Task {
            do {
                try await client.send(text)
            } catch {
                captured.finish(throwing: error)
            }
            self.removeOpening(streamId, token: token)
        }
        opening[streamId] = sendTask
        openingTokens[streamId] = token
        lock.unlock()
        return stream
    }

    /// 通知 dsh 停流（服务端收到 cancel 即终止该流，不再回终态帧）；
    /// 本地同时移除流表项，该 id 的后续帧按未知流丢弃。
    public func cancel(streamId: String) {
        cancel(streamId: streamId, finishContinuation: true)
    }

    private func cancel(streamId: String, finishContinuation: Bool) {
        lock.lock()
        let entry = streams.removeValue(forKey: streamId)
        let opener = opening.removeValue(forKey: streamId)
        openingTokens.removeValue(forKey: streamId)
        lock.unlock()
        if finishContinuation { entry?.continuation.finish() }
        let frame: [String: Any] = ["type": "cancel", "streamId": streamId]
        if ProcessInfo.processInfo.environment["DSH_DEBUG"] != nil {
            FileHandle.standardError.write(Data("mux-> \(Self.encode(frame))\n".utf8))
        }
        let text = Self.encode(frame)
        let client = entry?.client
        // 只按同一 streamId 串行：先等这条流自己的 open 帧发送任务收尾（成功或失败），
        // 再发 cancel。不同流的 open 之间没有先后要求，不做全局串行。
        Task {
            _ = await opener?.value
            guard let client else { return }
            _ = try? await client.send(text)
        }
    }

    /// 摘掉一条 open 发送任务的登记项：只在表里仍是这次 open 登记的令牌时移除，
    /// 迟到的旧任务不得清掉同一 id 上后来登记的项。
    private func removeOpening(_ streamId: String, token: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard openingTokens[streamId] == token else { return }
        openingTokens.removeValue(forKey: streamId)
        opening.removeValue(forKey: streamId)
    }

    /// 断线后重建：旧流一律失败，由调用方重新 open。
    public func reconnect() async throws {
        await close()
        try await connect()
    }

    /// 断线后重建并使用刷新后的凭据（dsh token 轮换后轻量重连必须换新 cookie）。
    public func reconnect(credentials: DshCredentials) async throws {
        await close()
        lock.lock()
        self.credentials = credentials
        lock.unlock()
        try await connect()
    }

    public func close() async {
        lock.lock()
        closing = true
        let gen = generation
        let client = ws
        let currentReader = reader
        let currentWatchdog = watchdog
        reader = nil
        watchdog = nil
        lock.unlock()
        currentWatchdog?.cancel()
        currentReader?.cancel()
        await client.close()
        failAll(MuxError.closed, generation: gen)
    }

    private func touch() {
        lock.lock(); lastActivity = Date(); lock.unlock()
    }

    /// reader 自己结束：只有不是主动关闭才通知上层。
    private func noteLost(_ reason: String, generation gen: Int) {
        lock.lock()
        let stale = closing || gen != generation
        lock.unlock()
        guard !stale else { return }
        onLost?(reason)
    }

    /// 每 5 秒看一眼有没有帧。服务端心跳是 2 秒一次，静默到阈值说明这条长流
    /// 已经没有对端——iOS 挂起后收不到 FIN，只能靠这个判据发现。
    private func startWatchdog(generation gen: Int) {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                guard let self else { return }
                self.lock.lock()
                let stale = self.closing || self.generation != gen
                let idle = Date().timeIntervalSince(self.lastActivity)
                let limit = self.silenceTimeout
                self.lock.unlock()
                if stale { return }
                guard idle > limit else { continue }
                self.onSilence?()
                await self.close()
                return
            }
        }
        lock.lock()
        guard !closing, generation == gen else {
            lock.unlock()
            task.cancel()
            return
        }
        watchdog?.cancel()
        watchdog = task
        lock.unlock()
    }

    private func dispatch(_ text: String) {
        if ProcessInfo.processInfo.environment["DSH_DEBUG"] != nil {
            FileHandle.standardError.write(Data("mux<- \(text.prefix(120))\n".utf8))
        }
        guard let data = text.data(using: .utf8),
              let frame = try? JSONSerialization.jsonObject(with: JSONTolerance.sanitize(data)) as? [String: Any],
              let type = frame["type"] as? String,
              let streamId = frame["streamId"] as? String else { return }
        lock.lock()
        let entry = streams[streamId]
        lock.unlock()
        guard let entry else { return }
        let continuation = entry.continuation

        switch type {
        case "item":
            if case .dropped = continuation.yield(frame["value"] ?? NSNull()) {
                lock.lock()
                streams[streamId] = nil
                lock.unlock()
                continuation.finish(throwing: MuxError.bufferOverflow)
                dropOverflowedConnection(entry.client)
            }
        case "end":
            lock.lock(); streams[streamId] = nil; lock.unlock()
            continuation.finish()
        case "error":
            let error = frame["error"] as? [String: Any]
            lock.lock(); streams[streamId] = nil; lock.unlock()
            continuation.finish(throwing: MuxError.remote(
                code: error?["code"] as? String ?? "unknown",
                message: error?["message"] as? String ?? "stream failed"
            ))
        default:
            break
        }
    }

    /// 流缓冲满：不动 closing（让 reader 退出时仍按「非主动断开」上报 onLost），
    /// 关掉这条 WebSocket，由上层按既有退避重连。
    private func dropOverflowedConnection(_ client: WebSocketClient) {
        Task { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isCurrent = self.ws === client
            let currentWatchdog = isCurrent ? self.watchdog : nil
            if isCurrent { self.watchdog = nil }
            self.lock.unlock()
            currentWatchdog?.cancel()
            await client.close()
        }
    }

    /// 只清掉指定代次的流：旧连接的 reader 晚一拍收尾时不得误杀新连接的流。
    private func failAll(_ error: Error, generation gen: Int) {
        lock.lock()
        let ids = streams.compactMap { $0.value.generation == gen ? $0.key : nil }
        let continuations = ids.compactMap { streams.removeValue(forKey: $0)?.continuation }
        lock.unlock()
        for continuation in continuations { continuation.finish(throwing: error) }
    }

    private static func encode(_ frame: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

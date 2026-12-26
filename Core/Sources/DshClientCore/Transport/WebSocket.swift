import Crypto
import Foundation
import NIOCore
import NIOPosix
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 最小 WebSocket 客户端：只做文本帧、ping/pong、close。
///
/// 不用 URLSessionWebSocketTask，是因为它要请求某个具体 URL；我们的连接在隧道里，
/// 而且 Linux 探针必须与 iOS 走同一份实现。
public final class WebSocketClient: @unchecked Sendable {
    public enum WSError: Error, Equatable {
        case handshakeRejected(status: Int)
        case badAccept
        case closed
        case notConnected
        /// 帧超过上限：读缓冲里只剩超限帧的畸形前缀，等下去只会越积越多。
        case frameTooLarge
        /// 握手在 `handshakeTimeout` 内没有完成（对端只接 TCP 不回 HTTP 响应等）。
        case handshakeTimeout
        /// 入站帧积压超过有界缓冲：不静默丢帧，直接断链交给上层重连。
        case inboundOverflow
    }

    /// 收到任何帧（文本、Ping、Pong）时回调，供上层判断"对端还活着"。
    /// 服务端每 2 秒发一次 Ping，这条信号比业务数据稳定得多。
    public var onActivity: (@Sendable () -> Void)?

    private let group: EventLoopGroup
    private var channel: Channel?
    /// 已建立 TCP、还在等握手响应的通道：close/超时必须能把它一起关掉。
    private var pendingChannel: Channel?
    private var activeAttempt: UUID?
    private var handshakeBox: HandshakeBox?
    private var closed = false
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?

    /// 单条连接最多积压的入站文本帧数。超过时不解码丢弃，而是断开连接让上层重连。
    static let maxBufferedFrames = 128
    /// 握手等待上限（秒）；对端只接 TCP 不回 HTTP 响应时不能无限挂住 refresh。
    public var handshakeTimeout: TimeInterval = 10

    /// `channel` 由事件循环（onOpen）与调用方线程（connect/send/close）共同读写，
    /// 一律经这两个方法过锁；调用方拿到引用后再 await，锁不跨 await 持有。
    private func currentChannel() -> Channel? {
        lock.lock()
        defer { lock.unlock() }
        return channel
    }

    public private(set) var incoming: AsyncThrowingStream<String, Error>!

    public init(group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.group = group
        var captured: AsyncThrowingStream<String, Error>.Continuation!
        incoming = AsyncThrowingStream<String, Error>(bufferingPolicy: .bufferingOldest(Self.maxBufferedFrames)) { captured = $0 }
        continuation = captured
    }

    public struct Handshake {
        public let host: String
        public let port: Int
        public let path: String
        public let cookie: String?
        public init(host: String, port: Int, path: String = "/api/remote.mux", cookie: String? = nil) {
            self.host = host
            self.port = port
            self.path = path
            self.cookie = cookie
        }
    }

    public func connect(_ handshake: Handshake) async throws {
        try Task.checkCancellation()
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let attempt = UUID()
        let promise = group.next().makePromise(of: Void.self)
        let box = HandshakeBox(promise: promise)
        lock.lock()
        if closed || channel != nil || activeAttempt != nil {
            lock.unlock()
            throw WSError.closed
        }
        activeAttempt = attempt
        handshakeBox = box
        pendingChannel = nil
        lock.unlock()

        let handler = HandshakeHandler(handshake: handshake, key: key,
            handshakeBox: box,
            onActivity: { [weak self] in self?.onActivity?() },
            onText: { [weak self] text in self?.deliver(text) },
            onClose: { [weak self] error in
                if let error { self?.continuation?.finish(throwing: error) } else { self?.continuation?.finish() }
            })

        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.pipeline.addHandler(handler)
            }

        let timeoutSeconds = min(max(handshakeTimeout, 0.001), 3_600)
        let timeoutTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000)) } catch { return }
            self?.abortAttempt(attempt, error: WSError.handshakeTimeout)
        }
        defer { timeoutTask.cancel() }

        let connected: Channel
        do {
            connected = try await bootstrap.connect(host: handshake.host, port: handshake.port).get()
        } catch {
            abortAttempt(attempt, error: error)
            throw error
        }
        if !registerPending(connected, attempt: attempt) {
            box.fail(WSError.closed)
        }
        do {
            try await withTaskCancellationHandler {
                try await box.future.get()
            } onCancel: { [weak self] in
                self?.abortAttempt(attempt, error: CancellationError())
            }
        } catch {
            abortAttempt(attempt, error: error)
            throw error
        }

        lock.lock()
        let valid = !closed && activeAttempt == attempt
        let pending = pendingChannel
        if valid {
            activeAttempt = nil
            handshakeBox = nil
            pendingChannel = nil
            channel = pending ?? connected
        }
        lock.unlock()
        guard valid else {
            try? await connected.close().get()
            throw WSError.closed
        }
    }

    public func send(_ text: String) async throws {
        guard let channel = currentChannel() else { throw WSError.notConnected }
        var buffer = channel.allocator.buffer(capacity: text.utf8.count)
        buffer.writeString(text)
        let frame = WebSocketFrame.encode(opcode: 0x1, payload: buffer)
        try await channel.writeAndFlush(frame).get()
    }

    public func close() async {
        lock.lock()
        closed = true
        let attempt = activeAttempt
        let box = handshakeBox
        let pending = pendingChannel
        let active = channel
        activeAttempt = nil
        handshakeBox = nil
        pendingChannel = nil
        channel = nil
        lock.unlock()

        if attempt != nil {
            box?.fail(WSError.closed)
        }
        if let pending {
            try? await pending.close().get()
        }
        if let active {
            let frame = WebSocketFrame.encode(opcode: 0x8, payload: ByteBuffer())
            _ = try? await active.writeAndFlush(frame).get()
            try? await active.close().get()
        }
        continuation?.finish()
    }

    /// 把一次握手的通道登记为待完成状态；close/超时/取消会据此关闭它。
    private func registerPending(_ channel: Channel, attempt: UUID) -> Bool {
        lock.lock()
        guard !closed, activeAttempt == attempt else {
            lock.unlock()
            channel.close(promise: nil)
            return false
        }
        pendingChannel = channel
        lock.unlock()
        return true
    }

    /// 只中止仍属于这次 attempt 的握手；过期 attempt 不得影响后续连接。
    private func abortAttempt(_ attempt: UUID, error: Error) {
        lock.lock()
        guard activeAttempt == attempt else {
            lock.unlock()
            return
        }
        activeAttempt = nil
        let box = handshakeBox
        handshakeBox = nil
        let pending = pendingChannel
        pendingChannel = nil
        lock.unlock()
        box?.fail(error)
        pending?.close(promise: nil)
    }

    /// 入站流满时不能静默丢帧：finish(throwing:) 并关通道，让 DshMux 报断开。
    private func deliver(_ text: String) {
        guard let continuation else { return }
        if case .dropped = continuation.yield(text) {
            continuation.finish(throwing: WSError.inboundOverflow)
            currentChannel()?.close(promise: nil)
        }
    }
}

/// 单次握手的一次性完成盒：handler（事件循环）与 close/timeout/取消（调用方线程）
/// 可能同时尝试完成同一个 NIO promise，这里保证只完成一次。
final class HandshakeBox: @unchecked Sendable {
    private let lock = NSLock()
    private let promise: EventLoopPromise<Void>
    private var completed = false

    init(promise: EventLoopPromise<Void>) {
        self.promise = promise
    }

    var future: EventLoopFuture<Void> { promise.futureResult }

    func succeed() { finish(nil) }

    func fail(_ error: Error) { finish(error) }

    private func finish(_ error: Error?) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        promise.futureResult.eventLoop.execute {
            if let error {
                self.promise.fail(error)
            } else {
                self.promise.succeed(())
            }
        }
    }
}

/// 握手 + 帧解析。握手完成后本 handler 常驻，把文本帧交给上层。
final class HandshakeHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let handshake: WebSocketClient.Handshake
    private let key: String
    /// 期望的 Sec-WebSocket-Accept 值：base64(SHA1(key + RFC 6455 魔串))。
    private let expectedAccept: String
    private let handshakeBox: HandshakeBox
    private let onText: (String) -> Void
    private let onClose: (Error?) -> Void

    private var handshakeBuffer = ByteBuffer()
    private var frameBuffer = ByteBuffer()
    private var didHandshake = false
    private var fragment = ByteBuffer()
    private let onActivity: () -> Void

    init(handshake: WebSocketClient.Handshake, key: String,
         handshakeBox: HandshakeBox,
         onActivity: @escaping () -> Void,
         onText: @escaping (String) -> Void,
         onClose: @escaping (Error?) -> Void) {
        self.handshake = handshake
        self.key = key
        // RFC 6455 §4.2.2：Accept 必须验值，只查头存在挡不住错误/伪造的握手。
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        self.expectedAccept = Data(digest).base64EncodedString()
        self.handshakeBox = handshakeBox
        self.onActivity = onActivity
        self.onText = onText
        self.onClose = onClose
    }

    func channelActive(context: ChannelHandlerContext) {
        var request = "GET \(handshake.path) HTTP/1.1\r\n"
        request += "Host: \(handshake.host):\(handshake.port)\r\n"
        request += "Upgrade: websocket\r\nConnection: Upgrade\r\n"
        request += "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n"
        if let cookie = handshake.cookie { request += "Cookie: \(cookie)\r\n" }
        request += "\r\n"
        var buffer = context.channel.allocator.buffer(capacity: request.utf8.count)
        buffer.writeString(request)
        context.writeAndFlush(NIOAny(buffer), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = self.unwrapInboundIn(data)
        // 握手完成后任何字节都算对端活动：Ping 也是帧，链路活着就不会有长静默。
        if didHandshake { onActivity() }
        if ProcessInfo.processInfo.environment["DSH_DEBUG"] != nil {
            FileHandle.standardError.write(Data("ws bytes=\(incoming.readableBytes) handshook=\(didHandshake)\n".utf8))
        }
        if !didHandshake {
            handshakeBuffer.writeBuffer(&incoming)
            // 按字节找 "\r\n\r\n"：Swift 把 CRLF 当一个 Character，用 String 的 distance
            // 得到的偏移会少于字节数，帧就会从错位处解析。
            let bytes = Array(handshakeBuffer.readableBytesView)
            guard let end = Self.headerEnd(in: bytes) else { return }
            let head = String(decoding: bytes[0..<(end - 4)], as: UTF8.self)
            let status = Int(head.split(separator: " ").dropFirst().first ?? "") ?? 0
            guard status == 101 else {
                let error = WebSocketClient.WSError.handshakeRejected(status: status)
                handshakeBox.fail(error)
                onClose(error)
                context.close(promise: nil)
                return
            }
            guard Self.headerValue(of: "sec-websocket-accept", in: head) == expectedAccept else {
                handshakeBox.fail(WebSocketClient.WSError.badAccept)
                onClose(WebSocketClient.WSError.badAccept)
                context.close(promise: nil)
                return
            }
            handshakeBox.succeed()
            didHandshake = true
            let consumed = end
            let leftover = handshakeBuffer.readableBytes - consumed
            incoming = leftover > 0 ? (handshakeBuffer.getSlice(at: consumed, length: leftover) ?? ByteBuffer()) : ByteBuffer()
            handshakeBuffer.clear()
        }
        frameBuffer.writeBuffer(&incoming)
        if ProcessInfo.processInfo.environment["DSH_DEBUG"] != nil {
            FileHandle.standardError.write(Data("ws frameBuffer=\(frameBuffer.readableBytes)\n".utf8))
        }
        decodeFrames(context: context)
    }

    /// 返回头部结束位置（含结尾的四个字节），找不到返回 nil。
    static func headerEnd(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for index in 0...(bytes.count - 4) where bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10 {
            return index + 4
        }
        return nil
    }

    /// 大小写不敏感地取一条响应头的值；按换行切头（行尾的 \r 一并去掉），首行状态行跳过。
    static func headerValue(of name: String, in head: String) -> String? {
        for line in head.split(whereSeparator: \.isNewline).dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            guard line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == name else { continue }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private func decodeFrames(context: ChannelHandlerContext) {
        while let frame = WebSocketFrame.decode(&frameBuffer) {
            switch frame.opcode {
            case 0x1, 0x0:
                fragment.writeImmutableBuffer(frame.payload)
                if frame.fin {
                    let text = fragment.getString(at: 0, length: fragment.readableBytes) ?? ""
                    fragment.clear()
                    if ProcessInfo.processInfo.environment["DSH_DEBUG"] != nil {
                        FileHandle.standardError.write(Data("ws<- \(text.prefix(80))\n".utf8))
                    }
                    onText(text)
                }
            case 0x8:
                onClose(nil)
                context.close(promise: nil)
            case 0x9:
                let pong = WebSocketFrame.encode(opcode: 0xA, payload: frame.payload)
                context.writeAndFlush(NIOAny(pong), promise: nil)
            default:
                break
            }
        }
        // 这一轮解完仍有超限残留：缓冲头要么声明了超过上限的帧长（帧永远解不出来），
        // 要么分片累积超限。继续等只是把字节留在缓冲里，主动断开交给上层重连。
        if frameBuffer.readableBytes > WebSocketFrame.maxFrameSize + 14
            || fragment.readableBytes > WebSocketFrame.maxFrameSize * 2 {
            onClose(WebSocketClient.WSError.frameTooLarge)
            context.close(promise: nil)
            return
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // 握手前断线（例如对端 401 后直接断开）必须让等待方失败，否则 connect 永远挂住。
        if !didHandshake { handshakeBox.fail(WebSocketClient.WSError.closed) }
        onClose(nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !didHandshake { handshakeBox.fail(error) }
        onClose(error)
        context.close(promise: nil)
    }
}

struct WebSocketFrame {
    /// 单帧上限：超过就当作「还不够一帧」，不分配、不转换。
    static let maxFrameSize = 16 * 1024 * 1024

    let fin: Bool
    let opcode: UInt8
    let payload: ByteBuffer

    /// 客户端发出的帧必须加掩码。
    static func encode(opcode: UInt8, payload: ByteBuffer) -> ByteBuffer {
        var out = ByteBuffer()
        out.writeInteger(UInt8(0x80 | opcode))
        let length = payload.readableBytes
        let mask: [UInt8] = (0..<4).map { _ in UInt8.random(in: 0...255) }
        if length < 126 {
            out.writeInteger(UInt8(0x80 | UInt8(length)))
        } else if length <= 0xFFFF {
            out.writeInteger(UInt8(0x80 | 126))
            out.writeInteger(UInt16(length))
        } else {
            out.writeInteger(UInt8(0x80 | 127))
            out.writeInteger(UInt64(length))
        }
        out.writeBytes(mask)
        var bytes = [UInt8](payload.readableBytesView)
        for index in bytes.indices { bytes[index] ^= mask[index % 4] }
        out.writeBytes(bytes)
        return out
    }

    static func decode(_ buffer: inout ByteBuffer) -> WebSocketFrame? {
        guard buffer.readableBytes >= 2 else { return nil }
        guard let first: UInt8 = buffer.getInteger(at: buffer.readerIndex),
              let second: UInt8 = buffer.getInteger(at: buffer.readerIndex + 1) else { return nil }
        let fin = (first & 0x80) != 0
        let opcode = first & 0x0F
        let masked = (second & 0x80) != 0
        var length = Int(second & 0x7F)
        var offset = 2
        if length == 126 {
            guard buffer.readableBytes >= 4, let value: UInt16 = buffer.getInteger(at: buffer.readerIndex + 2) else { return nil }
            length = Int(value); offset = 4
        } else if length == 127 {
            guard buffer.readableBytes >= 10, let value: UInt64 = buffer.getInteger(at: buffer.readerIndex + 2) else { return nil }
            // Int(value) 对 ≥2^63 的值会 trap；先按上限挡掉。
            guard value <= UInt64(Self.maxFrameSize) else { return nil }
            length = Int(value); offset = 10
        }
        var mask: [UInt8] = []
        if masked {
            guard buffer.readableBytes >= offset + 4 else { return nil }
            mask = (0..<4).compactMap { buffer.getInteger(at: buffer.readerIndex + offset + $0) }
            offset += 4
        }
        let (frameLength, lengthOverflow) = offset.addingReportingOverflow(length)
        guard !lengthOverflow, buffer.readableBytes >= frameLength else { return nil }
        var payload = buffer.getSlice(at: buffer.readerIndex + offset, length: length) ?? ByteBuffer()
        if masked {
            var bytes = [UInt8](payload.readableBytesView)
            for index in bytes.indices { bytes[index] ^= mask[index % 4] }
            payload.clear()
            payload.writeBytes(bytes)
        }
        buffer.moveReaderIndex(forwardBy: frameLength)
        return WebSocketFrame(fin: fin, opcode: opcode, payload: payload)
    }
}

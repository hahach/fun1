import CoreFoundation
import Foundation
import DshClientCore
#if canImport(Network)
import Network
#endif

/// 连接自愈完成（轻量重连或整栈重建）：上层据此清掉过期的错误提示并重拉数据。
extension Notification.Name {
    static let dshTransportRecovered = Notification.Name("dsh.transport.recovered")
    /// 网络不可用：上层给出断网提示；流被主动断掉以露出断开 UI（否则挂到超时）。
    static let dshTransportNetworkLost = Notification.Name("dsh.transport.networkLost")
    /// 开始自动重连（长流静默或断开后进入退避重试）：上层据此显示「正在重连」。
    /// 没有这条通知时，长流半死期间界面什么都不显示——RPC 还能通，列表照常返回。
    static let dshTransportRecovering = Notification.Name("dsh.transport.recovering")
    /// 进入降级态（SSH 通、dsh 未就绪）：上层据此露出「打开 SSH 终端」「重试 dsh」。
    /// 与 `dshTransportRecovered` 成对：那条发出来之后 `degraded` 必为 nil。
    static let dshTransportDegraded = Notification.Name("dsh.transport.degraded")
}

/// 连接在界面上的四态：只表达「现在能不能用」，不解释原因。
enum DshLinkState: Equatable {
    case ok
    case reconnecting
    case offline
    /// SSH 已连、dsh 未就绪（降级终态）。
    case degraded
}

/// 把 rowel 的端点层直接架在 dsh 的 mux 上：不再经过 Bridle，也不做 Noise。
///
/// `call` 走 `POST /api/<endpoint>`，`open` 走 `/api/remote.mux` 的逻辑流；
/// 两者的线格式在 Core 里已有实现，这里只做 `JSONValue` 与 `Any` 的换算。
final class DshTransport: HarnessTransport, @unchecked Sendable {
    /// 网络监听触发的重连在非主上下文跑，rpc/mux 会与界面线程并发读写，一律走锁。
    private let stateLock = NSLock()
    private var _rpc: DshRPC
    /// 整栈重连后本地端口与凭据可能复用上次值（同端口同 cookie），仍以 session 状态为准，故不是常量。
    private var _mux: DshMux

    private var rpc: DshRPC {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _rpc }
        set { stateLock.lock(); _rpc = newValue; stateLock.unlock() }
    }

    private var mux: DshMux {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _mux }
        set { stateLock.lock(); _mux = newValue; stateLock.unlock() }
    }
    /// 终端页复用同一条 SSH 连接。
    let dshSession: DshSession
    /// dshSession 是否仍归本 transport 所有：运行中降级会把会话移交给连接页
    /// （`handOffSession()`），此后 deinit 不得再关闭仍需复用的 SSH 会话。
    private var _ownsSession = true
    /// 单飞：同一时刻只跑一次重连。
    private let refreshLock = NSLock()
    private var refreshing: Task<Void, Error>?
    /// 前台网络恢复自动重连：回前台触发覆盖不了「人留在 App 内、网络断又来」。
    private let pathMonitor = NWPathMonitor()
    private let netLock = NSLock()
    private var netSatisfied = true
    /// 用户主动断开后置位：自愈循环与网络恢复路径见到它就退出，不再把 SSH 栈重建回来。
    private var _stopped = false
    private var stopped: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _stopped }
        set { stateLock.lock(); _stopped = newValue; stateLock.unlock() }
    }
    /// 传输代次：close() 自增；所有跨 await 的发布/回调前都校验。
    private var _epoch = 0

    private func operationCurrent(_ opEpoch: Int) -> Bool {
        if Task.isCancelled { return false }
        stateLock.lock()
        defer { stateLock.unlock() }
        return !_stopped && _epoch == opEpoch
    }

    private func ensureActive(_ opEpoch: Int) throws {
        if !operationCurrent(opEpoch) { throw CancellationError() }
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    /// 降级事实：非 nil 即「SSH 已连、dsh 未就绪」。
    ///
    /// 这里不是 `@Published`：本类不是 `ObservableObject`，重连在非主上下文跑，
    /// 面向界面的信号一律走 `post(_:)`（与 `.dshTransportRecovered` 同一条路子），
    /// 免得从后台线程发布 Combine 变更。它是与 `@Published private(set) var degraded`
    /// 等价的出口：界面读 `transport.degraded` 拿事实，靠 `.dshTransportDegraded` 知道变了。
    /// 降级期间 mux 已关：不要拿会话的 `localPort` 再建传输层。
    private var _degraded: Degraded?
    private(set) var degraded: Degraded? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _degraded }
        set { stateLock.lock(); _degraded = newValue; stateLock.unlock() }
    }

    init(session: DshSession) {
        dshSession = session
        // init 内直写后备存储：锁版访问器在全部存储属性就位前不可用。
        _rpc = DshRPC(baseURL: session.baseURL, credentials: session.credentials)
        _mux = DshMux(port: session.localPort, credentials: session.credentials)
        armLiveness(_mux)
        startNetworkMonitor()
    }

    /// 当前网络路径是否可用（NWPathMonitor 口径）：断网期间的自动重连触发者据此放弃尝试。
    var isNetworkSatisfied: Bool {
        netLock.lock(); defer { netLock.unlock() }
        return netSatisfied
    }

    /// 本传输是否已被停止（用户断开或会话所有权已移交）；只读供 DshBoard 等判断。
    var isStopped: Bool { stopped }

    deinit {
        pathMonitor.cancel()
        recovery?.cancel()
        // 尽力而为：先锁内取局部值再交给任务，deinit 里不捕获 self。
        stateLock.lock()
        let ownsSession = _ownsSession
        let closing = _mux
        let session = dshSession
        stateLock.unlock()
        Task {
            await closing.close()
            if ownsSession {
                await session.close()
            }
        }
    }

    /// 把 `dshSession` 的所有权移交给调用方（运行中降级交给连接页复用同一条 SSH）。
    /// 同时把本传输置为停止（代次自增、取消 recovery），挡住共享 DshBoard 后续的
    /// refresh/load；不取消在途 refreshing、不关闭 `dshSession`（它已交给连接页）。
    /// 移交后 deinit 仍关闭本 transport 的 mux，但不再关闭 `dshSession`；
    /// `close()` 不受影响，仍无条件关闭会话。
    func handOffSession() -> DshSession {
        stateLock.lock()
        _ownsSession = false
        _stopped = true
        _epoch += 1
        stateLock.unlock()
        cancelRecovery()
        return dshSession
    }

    /// 自愈/重建清理只关闭仍归本 transport 所有的会话；已移交给连接页的会话不误关。
    private func closeSessionIfOwned() async {
        stateLock.lock()
        let owns = _ownsSession
        let session = dshSession
        stateLock.unlock()
        if owns {
            await session.close()
        }
    }

    /// 通知一律投到主线程再发：订阅方（会话页）在闭包里改 @State。
    private func post(_ name: Notification.Name) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            DispatchQueue.main.async { NotificationCenter.default.post(name: name, object: nil) }
        }
    }

    /// 长流的两条失败信号：静默（对端没了但收不到 FIN）与断开（对端 close / 读错误）。
    /// 都交给同一个退避重连，不再等用户点横幅。
    private func armLiveness(_ mux: DshMux) {
        let timeout = mux.silenceTimeout
        mux.onSilence = { [weak self] in
            guard let self else { return }
            Diagnostics.shared.log(.warn, "传输", "长流静默超过 \(Int(timeout)) 秒，判定已断开")
            self.scheduleRecovery(trigger: "长流静默")
        }
        mux.onLost = { [weak self] reason in
            guard let self else { return }
            Diagnostics.shared.log(.warn, "传输", "长流断开：\(reason)")
            self.scheduleRecovery(trigger: "长流断开")
        }
    }

    private let recoveryLock = NSLock()
    private var recovery: Task<Void, Never>?
    private var recoveryToken: UUID?

    /// 断线自愈：500 ms 起、×2、上限 10 秒，成功即停——对齐上游浏览器的重连节奏。
    /// 重连本身走 refresh 的单飞锁，与手动点横幅并发时只会跑一次。
    private func scheduleRecovery(trigger: String) {
        if stopped { return }
        recoveryLock.lock()
        if recovery != nil { recoveryLock.unlock(); return }
        let token = UUID()
        let task = Task { [weak self] in
            defer {
                if let self { self.finishRecovery(token: token) }
            }
            var delay: TimeInterval = 0.5
            while !Task.isCancelled {
                guard let self else { return }
                // 已主动断开：这一轮不再睡、不再重连。
                if self.stopped { return }
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    return
                }
                // 睡眠期间可能被断开：调 refresh 之前再看一次。
                if Task.isCancelled || self.stopped { return }
                if !self.isNetworkSatisfied {
                    delay = min(delay * 2, 10)
                    continue
                }
                do {
                    try await self.refresh(trigger: trigger)
                    Diagnostics.shared.log(.info, "传输", "自动重连成功（\(trigger)）")
                    break
                } catch {
                    if self.stopped { return }
                    Diagnostics.shared.log(.warn, "传输", "自动重连失败：\(DshBoard.message(error))（\(trigger)）")
                    // 降级（SSH 通、dsh 不通）：自动重连停手，否则每一轮都会先拆 SSH 再重连，
                    // 而用户此刻很可能正用「打开 SSH 终端」在同一条 SSH 上自救。
                    // 降级事实已经交给界面，下一步由用户决定（重试 dsh / 开 shell / 断开）。
                    if (error as? DshSessionError)?.recovery == .retryDsh {
                        Diagnostics.shared.log(.warn, "传输", "停在降级态，等用户重试 dsh 或开 shell 自救（\(trigger)）")
                        break
                    }
                    delay = min(delay * 2, 10)
                }
            }
        }
        recovery = task
        recoveryToken = token
        recoveryLock.unlock()
        if !stopped {
            post(.dshTransportRecovering)
        }
    }

    private func finishRecovery(token: UUID) {
        recoveryLock.lock()
        if recoveryToken == token {
            recovery = nil
            recoveryToken = nil
        }
        recoveryLock.unlock()
    }

    /// 网络整体不可用时不重试：留给 NWPathMonitor，恢复后再连。
    private func cancelRecovery() {
        recoveryLock.lock()
        recoveryToken = nil
        recovery?.cancel()
        recovery = nil
        recoveryLock.unlock()
    }

    /// 用户主动断开：置停止标志（自愈循环据此退出）、掐掉在途重连，再关 mux 与 SSH 栈。
    func close() async {
        stateLock.lock()
        _stopped = true
        _epoch += 1
        stateLock.unlock()
        cancelRecovery()
        refreshLock.lock()
        let inFlight = refreshing
        refreshLock.unlock()
        if let inFlight {
            inFlight.cancel()
            _ = await inFlight.result
        }
        // mux 是计算属性（带锁），先取局部值再关闭。
        let closing = mux
        await closing.close()
        await dshSession.close()
    }

    /// 只在「满足 ↔ 不满足」跳变时动作：网络恢复后延迟一拍再单飞重连，
    /// 让路径先稳定、也把多次跳变合并成一次。
    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = path.status == .satisfied
            self.netLock.lock()
            let wasSatisfied = self.netSatisfied
            self.netSatisfied = satisfied
            self.netLock.unlock()
            guard wasSatisfied != satisfied else { return }
            if !satisfied {
                Diagnostics.shared.log(.warn, "传输", "网络不可用")
                post(.dshTransportNetworkLost)
                self.cancelRecovery()
                // 主动断流：mux 的流在断网时不失败（无 RST），会话页会永远停在「载入中」；
                // 断掉让跟随流立刻失败，露出既有的「连接已中断」横幅。
                Task { await self.mux.close() }
                return
            }
            Diagnostics.shared.log(.info, "传输", "网络恢复，1 秒后自动重连")
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if self.stopped { return }
                do { try await self.refresh(trigger: "网络恢复") }
                catch { Diagnostics.shared.log(.warn, "传输", "网络恢复后重连失败：\(DshBoard.message(error))") }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "dsh.netpath"))
    }

    /// 调试日志用：在已建立的 SSH 连接上跑一条命令。
    func runRemote(_ command: String) async throws -> String {
        try await dshSession.runRemote(command)
    }

    /// 建立 mux 的物理连接；失败会让所有流立刻报错。
    func connect() async throws {
        try await mux.connect()
    }

    /// 凭据失效或流断开时重建。
    ///
    /// 单飞：并发调用合并成一次（同一时刻只允许一个重连在跑，其余等待同一结果）。
    /// 轻量路径前先探本地端口——SSH 已死时它必然失败，白等一个超时只会让界面多抖一次。
    func refresh(trigger: String = "未标注") async throws {
        refreshLock.lock()
        if let inFlight = refreshing {
            refreshLock.unlock()
            Diagnostics.shared.log(.info, "传输", "重连已在途，合并本次请求（\(trigger)）")
            return try await inFlight.value
        }
        if stopped {
            refreshLock.unlock()
            throw CancellationError()
        }
        let task = Task<Void, Error> { [self] in
            defer {
                refreshLock.lock()
                refreshing = nil
                refreshLock.unlock()
            }
            let myEpoch = self.epochNow()
            try await performRefresh(trigger: trigger, epoch: myEpoch)
        }
        refreshing = task
        refreshLock.unlock()
        return try await task.value
    }

    private func epochNow() -> Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return _epoch
    }

    private func performRefresh(trigger: String, epoch myEpoch: Int) async throws {
        try ensureActive(myEpoch)
        // 降级态（SSH 通、dsh 未就绪）：本地端口是上一轮的旧值，`refreshCredentials()` 也会
        // 直接抛 `.dshNotReady`——轻量路径必然白跑一轮、还误报一次「轻量重连失败」。跳过它，
        // 直接进整栈重建，由 `rebuild()` 按 `recovery` 分流。
        if !dshSession.isDegraded {
            let probe = await TunnelProbe.check(localPort: dshSession.localPort, timeout: 2)
            if case .cancelled = probe.outcome {
                throw CancellationError()
            }
            try ensureActive(myEpoch)
            if probe.isAlive {
                do {
                    let fresh = try await dshSession.refreshCredentials()
                    try ensureActive(myEpoch)
                    let freshRPC = DshRPC(baseURL: dshSession.baseURL, credentials: fresh)
                    let currentMux = mux
                    // 轻量重连也必须用刷新后的 cookie；旧凭据在 token 轮换后必被 401。
                    try await currentMux.reconnect(credentials: fresh)
                    do {
                        try ensureActive(myEpoch)
                    } catch {
                        await currentMux.close()
                        await closeSessionIfOwned()
                        throw error
                    }
                    stateLock.lock()
                    let stillActive = !_stopped && _epoch == myEpoch && !Task.isCancelled
                    if stillActive {
                        _rpc = freshRPC
                        _degraded = nil
                    }
                    stateLock.unlock()
                    if !stillActive {
                        await currentMux.close()
                        await closeSessionIfOwned()
                        throw CancellationError()
                    }
                    Diagnostics.shared.log(.info, "传输", "轻量重连成功（\(trigger)）")
                    if operationCurrent(myEpoch) {
                        post(.dshTransportRecovered)
                    }
                    return
                } catch {
                    if !operationCurrent(myEpoch) {
                        let closing = mux
                        await closing.close()
                        await closeSessionIfOwned()
                        throw CancellationError()
                    }
                    if isCancellation(error) {
                        throw CancellationError()
                    }
                    if error is DshTimeoutError {
                        Diagnostics.shared.log(.warn, "传输", "轻量重连超时：\(DshBoard.message(error))（\(trigger)）")
                        throw error
                    }
                    Diagnostics.shared.log(.warn, "传输", "轻量重连失败：\(DshBoard.message(error))（\(trigger)）")
                }
            } else {
                Diagnostics.shared.log(.warn, "传输", "本地端口无响应（\(probe.summary)），直接整栈重建（\(trigger)）")
            }
        } else {
            Diagnostics.shared.log(.info, "传输", "会话在降级态（dsh 未就绪），跳过轻量重连，直接整栈重建（\(trigger)）")
        }
        try ensureActive(myEpoch)
        await mux.close()
        try ensureActive(myEpoch)
        // 刚回前台时整栈重建本身也可能撞上还没散尽的旧套接字（io close channel）。
        // 重试一次，仍失败才把错误交给上层。
        do {
            try await rebuild(epoch: myEpoch)
            do {
                try ensureActive(myEpoch)
            } catch {
                let closing = mux
                await closing.close()
                await closeSessionIfOwned()
                throw error
            }
            Diagnostics.shared.log(.info, "传输", "整栈重建成功（\(trigger)）")
            if operationCurrent(myEpoch) {
                post(.dshTransportRecovered)
            }
        } catch {
            try ensureActive(myEpoch)
            if isCancellation(error) { throw CancellationError() }
            if error is DshTimeoutError { throw error }
            // 降级（SSH 通、dsh 不通）：**不要**再安排第二次整栈重建——重试治不了 dsh 不通，
            // 只会把刚留住的 SSH 再拆一遍。降级事实已由 `rebuild()` 交给界面，
            // 下一步由用户决定（连接页「重试 dsh」／「打开 SSH 终端」）或退避循环另起一轮。
            if (error as? DshSessionError)?.recovery == .retryDsh { throw error }
            Diagnostics.shared.log(.warn, "传输", "整栈重建失败：\(DshBoard.message(error))，600ms 后重试（\(trigger)）")
            try await Task.sleep(nanoseconds: 600_000_000)
            try ensureActive(myEpoch)
            try await rebuild(epoch: myEpoch)
            do {
                try ensureActive(myEpoch)
            } catch {
                let closing = mux
                await closing.close()
                await closeSessionIfOwned()
                throw error
            }
            Diagnostics.shared.log(.info, "传输", "整栈重建重试成功（\(trigger)）")
            if operationCurrent(myEpoch) {
                post(.dshTransportRecovered)
            }
        }
    }

    /// 整栈重建：SSH 连接、本地转发、凭据、mux 全部换新。
    ///
    /// 失败按 `DshSessionError.recovery` 分流——Core 已把「SSH 通」与「dsh 通」拆开：
    /// - `.retryDsh`：SSH 连上了、dsh 那几步没通（`restart()` 会保留 SSH、置降级态）。
    ///   此时**不建新 mux**：降级会话的 `localPort` 是 0 或上一轮的旧值，建出来也连不上。
    ///   把降级事实记下来（通知界面）后原样抛出，交给调用方决定下一步。
    /// - `.rebuildStack` / `.connect`：SSH 这一层不可用（或压根没连上）：
    ///   抛给 `performRefresh`，它 600ms 后再整栈重建一次。
    private func rebuild(epoch myEpoch: Int) async throws {
        try ensureActive(myEpoch)
        do {
            try await dshSession.restart()
        } catch let error as DshSessionError where error.recovery == .retryDsh {
            try ensureActive(myEpoch)
            let value = error.degraded
            stateLock.lock()
            let active = !_stopped && _epoch == myEpoch && !Task.isCancelled
            if active { _degraded = value }
            stateLock.unlock()
            if !active { throw CancellationError() }
            Diagnostics.shared.log(.warn, "传输", "整栈重建停在降级态：\(value?.message ?? "dsh 未就绪")")
            if operationCurrent(myEpoch) {
                post(.dshTransportDegraded)
            }
            throw error
        } catch {
            try ensureActive(myEpoch)
            if isCancellation(error) { throw CancellationError() }
            if error is DshTimeoutError { throw error }
            throw error
        }
        do {
            try ensureActive(myEpoch)
        } catch {
            await closeSessionIfOwned()
            throw error
        }
        let rebuilt = DshMux(port: dshSession.localPort, credentials: dshSession.credentials)
        armLiveness(rebuilt)
        do {
            try await rebuilt.connect()
        } catch {
            // 连不上就把这条新 mux 关掉，别留下没人认领的 WebSocket。
            await rebuilt.close()
            try ensureActive(myEpoch)
            if isCancellation(error) { throw CancellationError() }
            if error is DshTimeoutError { throw error }
            throw error
        }
        do {
            try ensureActive(myEpoch)
        } catch {
            await rebuilt.close()
            await closeSessionIfOwned()
            throw error
        }
        // 连上之后才一起发布：mux 先、rpc 后。降级已在 `restart()` 里升回就绪，这里一并清掉。
        let fresh = DshRPC(baseURL: dshSession.baseURL, credentials: dshSession.credentials)
        stateLock.lock()
        let current = !_stopped && _epoch == myEpoch && !Task.isCancelled
        if current {
            _mux = rebuilt
            _rpc = fresh
            _degraded = nil
        }
        stateLock.unlock()
        if !current {
            await rebuilt.close()
            await closeSessionIfOwned()
            throw CancellationError()
        }
    }

    func call(_ endpoint: String, _ args: JSONValue) async throws -> JSONValue {
        let started = Date()
        do {
            let value = try await rpc.call(endpoint, args: args.toAny())
            if RemoteLog.shared.isEnabled {
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                Diagnostics.shared.log(.info, "调用", "\(endpoint) 成功 \(ms)ms")
            }
            return JSONValue(any: value)
        } catch {
            Diagnostics.shared.log(.fail, "调用", "\(endpoint)：\(DshBoard.message(error))")
            throw error
        }
    }

    func open(_ endpoint: String, _ args: JSONValue) async -> TunnelStream {
        let sid = UUID().uuidString
        do {
            let stream = try mux.open(endpoint: endpoint, payload: ["args": args.toAny()])
            // 泵任务装进引用盒：消费侧终止与 TunnelStream.cancel 都要能取消它；
            // 取消会结束内层迭代，mux 流的 onTermination 随之把 cancel 帧发给 dsh。
            final class Pump { var task: Task<Void, Never>? }
            let pump = Pump()
            let items = AsyncThrowingStream<JSONValue, Error>(bufferingPolicy: .bufferingOldest(128)) { continuation in
                pump.task = Task { [weak self] in
                    do {
                        for try await item in stream {
                            switch continuation.yield(JSONValue(any: item)) {
                            case .dropped:
                                continuation.finish(throwing: DshMux.MuxError.bufferOverflow)
                                self?.scheduleRecovery(trigger: "流缓冲超限")
                                return
                            default:
                                break
                            }
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in pump.task?.cancel() }
            }
            return TunnelStream(sid: sid, items: items, cancel: { pump.task?.cancel() })
        } catch {
            let items = AsyncThrowingStream<JSONValue, Error> { $0.finish(throwing: error) }
            return TunnelStream(sid: sid, items: items, cancel: {})
        }
    }
}

/// 视图层依赖的传输面：dsh 侧全部能力为真，SSH 会话就是本类的 `dshSession`。
extension DshTransport: RowelTransport {
    var sshSession: DshSession? { dshSession }
    var connectionKind: ConnectionKind { .dsh }
    var capabilities: TransportCapabilities { .dsh }
}

extension JSONValue {
    init(any value: Any) {
        switch value {
        case is NSNull:
            self = .null
        // NSNumber 必须先接：JSONSerialization 的数字都是 __NSCFNumber，
        // 而 Swift 的动态转换会把 0/1 判成 Bool。先走 Bool 分支，数字 0 就落进 .bool(false)，
        // 之后 .intValue 返回 nil——草稿响应会被认成形状不认识。
        // 只有真正的 CFBoolean 才算布尔，其余（含 0、1）一律按数字收，0 不能落到 Bool。
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        // 兜底：Swift 原生 Bool 若没走 NSNumber 分支（理论上不会），仍按布尔收。
        case let bool as Bool:
            self = .bool(bool)
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            self = .array(array.map(JSONValue.init(any:)))
        case let object as [String: Any]:
            self = .object(object.mapValues(JSONValue.init(any:)))
        default:
            self = .null
        }
    }

    func toAny() -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return value
        case .string(let value): return value
        case .array(let items): return items.map { $0.toAny() }
        case .object(let fields): return fields.mapValues { $0.toAny() }
        }
    }
}

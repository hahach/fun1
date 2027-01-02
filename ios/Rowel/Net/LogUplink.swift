import Combine
import Foundation
import DshClientCore

/// 日志回传的日志主机选择：优先历史上实际连过的 dsh 主机，档案不存在时退到已保存列表的第一台。
enum LogHostSelection {
    /// 最近一次成功连上的 dsh 主机（`user@host:port`）。
    static let lastUsedKey = "ssh.lastUsedHost"

    static func select(profiles: [Profile], lastUsedAddress: String?) -> Profile? {
        guard let address = selectAddress(addresses: profiles.map(\.address), lastUsedAddress: lastUsedAddress) else {
            return nil
        }
        return profiles.first { $0.address == address }
    }

    /// 纯地址选择：优先 lastUsed 命中，否则退到已保存列表的第一台。
    static func selectAddress(addresses: [String], lastUsedAddress: String?) -> String? {
        if let lastUsedAddress, addresses.contains(lastUsedAddress) {
            return lastUsedAddress
        }
        return addresses.first
    }

    static func selected(defaults: UserDefaults = .standard) -> Profile? {
        let profiles = (try? store().loadAll()) ?? []
        return select(profiles: profiles, lastUsedAddress: defaults.string(forKey: lastUsedKey))
    }

    /// 有私钥且档案里已有该主机指纹的选中主机；未知/变化的主机指纹不会被静默信任。
    static func usable(defaults: UserDefaults = .standard) -> Profile? {
        guard let profile = selected(defaults: defaults), isUsable(profile) else { return nil }
        return profile
    }

    /// 日志专用 SSH 的前提：私钥非空，且档案里已经记录过这台主机的指纹。
    static func isUsable(_ profile: Profile) -> Bool {
        isUsable(
            privateKeyPEM: profile.privateKeyPEM,
            host: profile.host,
            port: profile.port,
            knownHosts: profile.hosts.rawEntries
        )
    }

    /// 与 Profile 无关的纯判定，供测试直接覆盖。
    static func isUsable(privateKeyPEM: String, host: String, port: Int, knownHosts: [String: String]) -> Bool {
        guard !privateKeyPEM.isEmpty else { return false }
        let knownKey = KnownHosts.key(host: host, port: port)
        guard let fingerprint = knownHosts[knownKey], !fingerprint.isEmpty else { return false }
        return true
    }

    static func remember(address: String, defaults: UserDefaults = .standard) {
        defaults.set(address, forKey: lastUsedKey)
    }

    static func remember(_ profile: Profile, defaults: UserDefaults = .standard) {
        remember(address: profile.address, defaults: defaults)
    }

    /// 与连接页的 ProfileStore 同目录：Application Support/dafeiyu-dsh-client。
    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("dafeiyu-dsh-client", isDirectory: true)
    }

    static func store() -> ProfileStore {
        ProfileStore(directory: supportDirectory)
    }
}

/// 日志专用 SSH 的退避：5s → 15s → 30s → 60s 封顶；成功连上后由调用方 reset。
struct LogUplinkBackoff: Equatable, Sendable {
    static let delays: [TimeInterval] = [5, 15, 30, 60]

    private(set) var failures = 0

    mutating func recordFailure() -> TimeInterval {
        failures += 1
        return Self.delay(afterFailures: failures)
    }

    mutating func reset() {
        failures = 0
    }

    static func delay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return delays[min(failures - 1, delays.count - 1)]
    }
}

enum LogUplinkState: Equatable, Sendable {
    case idle
    case disabled
    case noHost
    case unavailable(host: String?, message: String)
    case connecting(host: String)
    case active(host: String)
    case waiting(host: String?, message: String, retryIn: TimeInterval)

    var statusText: String {
        switch self {
        case .idle:
            return "未启动（仅 myAILab 连接期间回传）"
        case .disabled:
            return "已关闭"
        case .noHost:
            return "没有保存的 dsh 主机档案，无法回传"
        case .unavailable(let host, let message):
            return "\(host ?? "日志主机") 不可用：\(message)"
        case .connecting(let host):
            return "正在连接日志主机 \(host)…"
        case .active(let host):
            return "正在回传（日志主机 \(host)）"
        case .waiting(let host, let message, let retryIn):
            return "\(host ?? "日志主机") 回传失败：\(message)；\(Int(retryIn.rounded(.up))) 秒后重试"
        }
    }
}

/// 只做日志命令的 SSH 通道。
///
/// 生命周期只归这里：myAILab 连接成功后由连接页 `refresh()` 启动，断开/关闭或 dsh transport
/// 接管时 `stop()`。任何失败都不阻断 myAILab，失败原因发布给设置页并写进诊断；
/// 重试按 `LogUplinkBackoff` 自愈，不再经过 `SensitiveGate`。
final class LogUplink: ObservableObject, @unchecked Sendable {
    static let shared = LogUplink()

    @Published private(set) var state: LogUplinkState = .idle
    @Published private(set) var host: String?
    @Published private(set) var lastError: String?

    private struct Active {
        let session: Session
        var token: UUID?
    }

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let selectHost: () -> Profile?
    private var generation = 0
    private var loopTask: Task<Void, Never>?
    private var loopAddress: String?
    /// 循环是否仍在跑：任务可能在任何一次 await 前就结束，不能只靠 loopTask 是否为 nil 判断。
    private var loopActive = false
    private var active: Active?

    init(
        defaults: UserDefaults = .standard,
        selectHost: @escaping () -> Profile? = { LogHostSelection.selected() }
    ) {
        self.defaults = defaults
        self.selectHost = selectHost
    }

    /// 按当前开关与选中主机重新评估。只在 myAILab 连接期间调用；
    /// 关闭开关时也用它把状态落成 `disabled`。
    func refresh() {
        guard defaults.bool(forKey: RemoteLog.enabledKey) else {
            stop()
            publish(state: .disabled, host: selectHost()?.address)
            setError(nil)
            return
        }
        // 无主机/缺私钥也进循环：每轮重新选主机与读档案，按退避自动接上。
        startLoopIfNeeded(profile: selectHost())
    }

    /// 停止日志专用 SSH 与 sink，不清内存缓冲（未发完的行留给下一个 sink）。
    func stop() {
        lock.lock()
        generation &+= 1
        let task = loopTask
        let current = active
        loopTask = nil
        loopAddress = nil
        loopActive = false
        active = nil
        lock.unlock()
        task?.cancel()
        current?.session.finish()
        if let token = current?.token { RemoteLog.shared.detach(token: token) }
        RemoteLog.shared.detach(owner: .myAILab)
        if let session = current?.session { Task { await session.close() } }
        publish(state: .idle, host: selectHost()?.address)
        setError(nil)
    }

    private func startLoopIfNeeded(profile: Profile?) {
        lock.lock()
        let running = loopActive
        let currentAddress = loopAddress
        lock.unlock()
        if running, currentAddress == profile?.address {
            publishHost(profile?.address)
            return
        }
        replaceLoop(profile: profile)
    }

    private func replaceLoop(profile: Profile?) {
        lock.lock()
        generation &+= 1
        let gen = generation
        let oldTask = loopTask
        let oldActive = active
        active = nil
        loopTask = nil
        loopAddress = profile?.address
        loopActive = true
        lock.unlock()
        oldTask?.cancel()
        oldActive?.session.finish()
        if let token = oldActive?.token { RemoteLog.shared.detach(token: token) }
        RemoteLog.shared.detach(owner: .myAILab)
        let oldSession = oldActive?.session
        let task = Task { [weak self] in
            await oldSession?.close()
            await self?.runLoop(generation: gen)
        }
        lock.lock()
        if generation == gen {
            loopTask = task
        } else {
            task.cancel()
        }
        lock.unlock()
        if let profile {
            publish(state: .connecting(host: profile.address), host: profile.address)
        } else {
            publish(state: .noHost, host: nil)
        }
        setError(nil)
    }

    private func runLoop(generation gen: Int) async {
        defer {
            lock.lock()
            if generation == gen {
                loopActive = false
                loopTask = nil
                loopAddress = nil
            }
            lock.unlock()
        }
        var backoff = LogUplinkBackoff()
        while true {
            if Task.isCancelled || !isCurrent(gen) { return }
            guard defaults.bool(forKey: RemoteLog.enabledKey) else {
                publish(state: .disabled, host: selectHost()?.address, generation: gen)
                return
            }
            guard let profile = selectHost() else {
                publish(state: .noHost, host: nil, generation: gen)
                setError(nil, generation: gen)
                let delay = backoff.recordFailure()
                if !(await sleep(delay, generation: gen)) { return }
                continue
            }
            guard !profile.privateKeyPEM.isEmpty else {
                let message = "选中的日志主机缺少私钥"
                publish(state: .unavailable(host: profile.address, message: message), host: profile.address, generation: gen)
                setError(message, generation: gen)
                Diagnostics.shared.log(.warn, "日志回传", "\(profile.address) 不可用：\(message)")
                let delay = backoff.recordFailure()
                if !(await sleep(delay, generation: gen)) { return }
                continue
            }
            publish(state: .connecting(host: profile.address), host: profile.address, generation: gen)
            let outcome = await attempt(profile: profile, generation: gen)
            switch outcome {
            case .stopped:
                return
            case .connectedThenFailed(let message):
                backoff.reset()
                let delay = backoff.recordFailure()
                if !(await waitAfterFailure(message, profile: profile, delay: delay, generation: gen)) { return }
            case .failed(let message):
                let delay = backoff.recordFailure()
                if !(await waitAfterFailure(message, profile: profile, delay: delay, generation: gen)) { return }
            }
        }
    }

    private enum AttemptOutcome {
        case stopped
        case connectedThenFailed(String)
        case failed(String)
    }

    private func waitAfterFailure(
        _ message: String,
        profile: Profile,
        delay: TimeInterval,
        generation gen: Int
    ) async -> Bool {
        guard !Task.isCancelled, isCurrent(gen) else { return false }
        publish(state: .waiting(host: profile.address, message: message, retryIn: delay), host: profile.address, generation: gen)
        setError(message, generation: gen)
        Diagnostics.shared.log(.warn, "日志回传", "\(profile.address) 回传失败：\(message)；\(Int(delay)) 秒后重试")
        return await sleep(delay, generation: gen)
    }

    private func attempt(profile: Profile, generation gen: Int) async -> AttemptOutcome {
        let endpoint = profile.endpoint
        let knownKey = KnownHosts.key(host: endpoint.host, port: endpoint.port)
        // 严格用档案 knownHosts：没有记录就根本不去连，绝不让 Core 的 TOFU 静默接受未知主机。
        guard let known = profile.hosts.rawEntries[knownKey], !known.isEmpty else {
            let message = "档案未记录主机 \(endpoint.host):\(endpoint.port) 的指纹，已拒绝连接未知主机；先到 dsh 主机连接页连接一次"
            return .failed(message)
        }
        let observation = HostKeyObservation()
        let connection: SSHClientConnection
        do {
            connection = try makeConnection(profile: profile, observation: observation)
        } catch {
            return .failed(Self.keyMessage(error))
        }
        let session = Session(connection: connection)
        lock.lock()
        guard generation == gen else {
            lock.unlock()
            await connection.close()
            return .stopped
        }
        active = Active(session: session, token: nil)
        lock.unlock()

        var token: UUID?
        do {
            _ = try await connection.connect()
            if Task.isCancelled || !isCurrent(gen) {
                await release(session: session, token: token)
                return .stopped
            }
            // 双保险：档案里已有指纹时 TOFU 不会走 newHost；万一发生也绝不继续用这条连接。
            if observation.sawUnknownHost {
                await release(session: session, token: token)
                return .failed("主机密钥未记录，已拒绝回传日志")
            }
            if let rejection = observation.rejection {
                await release(session: session, token: token)
                return .failed("主机密钥已变更：档案记录 \(rejection.known)，本次连接出示 \(rejection.presented)")
            }
            let attachToken = attachSink(session: session)
            token = attachToken
            lock.lock()
            if generation == gen { active?.token = attachToken }
            lock.unlock()
            guard isCurrent(gen), !Task.isCancelled else {
                await release(session: session, token: token)
                return .stopped
            }
            publish(state: .active(host: profile.address), host: profile.address, generation: gen)
            Diagnostics.shared.log(.info, "日志回传", "已连接日志主机 \(profile.address)")
            Task { await RemoteLog.shared.flush() }
            let failure = await session.waitForFailure()
            if Task.isCancelled || !isCurrent(gen) {
                await release(session: session, token: token)
                return .stopped
            }
            let message = failure.map { DshBoard.message($0) } ?? "SSH 日志通道已关闭"
            await release(session: session, token: token)
            return .connectedThenFailed(RemoteLog.redact(message))
        } catch {
            let stillCurrent = isCurrent(gen) && !Task.isCancelled
            await release(session: session, token: token)
            if !stillCurrent { return .stopped }
            return .failed(RemoteLog.redact(DshBoard.message(error)))
        }
    }

    private func makeConnection(profile: Profile, observation: HostKeyObservation) throws -> SSHClientConnection {
        let key = try SSHKey.loadEd25519(profile.privateKeyPEM)
        return SSHClientConnection(
            endpoint: profile.endpoint,
            key: key,
            knownHosts: profile.hosts
        ) { decision in
            observation.record(decision)
        }
    }

    private func attachSink(session: Session) -> UUID {
        let connection = session.connection
        return RemoteLog.shared.attach(owner: .myAILab) { command in
            do {
                _ = try await connection.run(command)
            } catch {
                session.report(error)
                throw error
            }
        }
    }

    private func release(session: Session, token: UUID?) async {
        if let token { RemoteLog.shared.detach(token: token) }
        lock.lock()
        if active?.session === session { active = nil }
        lock.unlock()
        session.finish()
        await session.close()
    }

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == gen
    }

    private func sleep(_ seconds: TimeInterval, generation gen: Int) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        } catch {
            return false
        }
        return isCurrent(gen)
    }

    private static func keyMessage(_ error: Error) -> String {
        if let load = error as? SSHKey.LoadError {
            switch load {
            case .empty: return "日志主机的私钥为空"
            case .notEd25519: return "日志主机的私钥不是 ed25519"
            case .encrypted: return "日志主机的私钥已加密，无法用于日志回传"
            }
        }
        return DshBoard.message(error)
    }

    // MARK: - 发布（@Published 只在主线程改）

    private func publish(state: LogUplinkState, host: String?, generation: Int? = nil) {
        let apply = { [weak self] in
            guard let self else { return }
            if let generation, !self.isCurrent(generation) { return }
            self.state = state
            self.host = host
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func publishHost(_ host: String?) {
        let apply: () -> Void = { [weak self] in
            if let self { self.host = host }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func setError(_ message: String?, generation: Int? = nil) {
        let apply = { [weak self] in
            guard let self else { return }
            if let generation, !self.isCurrent(generation) { return }
            self.lastError = message
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
}

/// 一条日志专用 SSH 会话：连接 + 失败信号。
private final class Session: @unchecked Sendable {
    let connection: SSHClientConnection
    private let stream: AsyncStream<Error>
    private let continuation: AsyncStream<Error>.Continuation

    init(connection: SSHClientConnection) {
        self.connection = connection
        let pair = AsyncStream<Error>.makeStream()
        self.stream = pair.stream
        self.continuation = pair.continuation
    }

    func report(_ error: Error) {
        continuation.yield(error)
        continuation.finish()
    }

    func finish() {
        continuation.finish()
    }

    func waitForFailure() async -> Error? {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    func close() async {
        await connection.close()
    }
}

/// 记录主机密钥回调：档案已有指纹时不应出现 firstContact/rejected；出现就绝不继续。
private final class HostKeyObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var unknown = false
    private var rejected: (known: String, presented: String)?

    func record(_ decision: TOFUHostKeyDelegate.Decision) {
        lock.lock()
        defer { lock.unlock() }
        switch decision {
        case .firstContact(_):
            unknown = true
        case .rejected(let known, let presented):
            rejected = (known, presented)
        case .trusted:
            break
        }
    }

    var sawUnknownHost: Bool {
        lock.lock()
        defer { lock.unlock() }
        return unknown
    }

    var rejection: (known: String, presented: String)? {
        lock.lock()
        defer { lock.unlock() }
        return rejected
    }
}

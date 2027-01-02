import Foundation

/// 远端日志的目标文件：dsh/无连接写 app-*.log，myAILab 连接期间写 myailab-*.log。
enum RemoteLogTarget: String, Sendable, Equatable, Hashable {
    case app
    case myAILab = "myailab"

    func fileName(day: String) -> String {
        "\(rawValue)-\(day).log"
    }
}

/// 调试用：把诊断日志经 SSH 追加到主机的缓存目录。
///
/// 写入目标是 `$HOME/.cache/dsh-ios-debug`（由 shell 展开 $HOME，公开仓源码里不出现主机路径）；
/// 主机侧 `.tmp/ios-app/logs` 是指向它的软链，清理任一侧即可，软链由窗口重建。
///
/// 分文件：每条日志在 append 时就按当时的连接类型定下目标（dsh/无连接 → `app-*.log`，
/// myAILab 连接期间 → `myailab-*.log`）；缓冲里的旧行跨 sink 交接后仍写回自己的目标文件。
///
/// 保留策略：进程内首次成功写入前删掉 14 天前的 `app-*.log*` 与 `myailab-*.log*`；
/// 当天文件超过 8 MB 时先转存为 `.1`（覆盖旧的 `.1`）。
///
/// 缓冲只在内存里（上限 1000 条），绝不落本机盘。没有 sink 时仍按各自目标缓冲日志，
/// 等下一个日志通道接上再发；sink 交接/断开不清空未发完的行。
final class RemoteLog: @unchecked Sendable {
    static let shared = RemoteLog()
    static let enabledKey = "debug.remoteLog"

    enum Owner: Equatable, Sendable {
        case dsh
        case myAILab
    }

    private struct Line: Sendable {
        let target: RemoteLogTarget
        let text: String
    }

    private struct Group: Sendable {
        let target: RemoteLogTarget
        let lines: [String]
    }

    /// 保留天数：更早的按天文件在首次成功写入前删掉。
    private static let keepDays = 14
    /// 单文件上限（字节）：超过就转存为 `.1`。
    private static let sizeLimit = 8 * 1024 * 1024
    /// 内存缓冲上限：断线/交接期间不无限增长。
    private static let maxBuffer = 1000
    private static let directory = "$HOME/.cache/dsh-ios-debug"
    /// UIKit 进入后台时发出的通知名（Store 层不直接依赖 UIKit 的 MainActor 标注）。
    private static let didEnterBackgroundNotification = Notification.Name("UIApplicationDidEnterBackgroundNotification")

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var buffer: [Line] = []
    /// 一条主机命令。可抛错：清理与轮转失败只记 warn，不影响写日志。
    private var sink: ((String) async throws -> Void)?
    private var sinkOwner: Owner?
    private var sinkToken: UUID?
    /// 新追加日志的目标文件；由连接类型设置，与 sink 是否存在无关。
    private var route: RemoteLogTarget = .app
    private var timer: Task<Void, Never>?
    /// 本进程是否已成功做过按天清理。
    private var didSweep = false
    /// 每次 attach/detach 递增：旧的落盘流程据此停手，旧主机的缓冲也不会串写给新 sink。
    private var epoch = 0
    /// 正在落盘的代次（nil 表示空闲）。按代次记，换 sink 后新 sink 不必等旧 sink。
    private var flushingEpoch: Int?
    private var backgroundObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // 进入后台前尽量把内存里的行发出去；发不出去的仍留在内存，不落本机盘。
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: Self.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.flush() }
        }
    }

    deinit {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
    }

    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }

    /// 新追加的日志写哪个文件；由连接类型决定，与 sink 是否存在无关。
    func setRoute(_ target: RemoteLogTarget) {
        lock.lock()
        route = target
        lock.unlock()
    }

    /// 接上一条 SSH sink。不清缓冲：旧连接未发完的行按各自目标文件由新 sink 继续发。
    @discardableResult
    func attach(owner: Owner, sink: @escaping (String) async throws -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        self.sink = sink
        sinkOwner = owner
        sinkToken = token
        epoch &+= 1
        if timer == nil {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { return }
                    await self?.flush()
                }
            }
        }
        lock.unlock()
        return token
    }

    /// 只断开自己的 sink：别人已经接手时 no-op。
    func detach(token: UUID) {
        lock.lock()
        guard sinkToken == token else { lock.unlock(); return }
        clearSinkLocked()
        lock.unlock()
    }

    func detach(owner: Owner) {
        lock.lock()
        guard sinkOwner == owner else { lock.unlock(); return }
        clearSinkLocked()
        lock.unlock()
    }

    /// 显式关闭调试日志时用：不管当前属于谁都断开 sink。缓冲保留在内存里。
    func detachAll() {
        lock.lock()
        clearSinkLocked()
        lock.unlock()
    }

    private func clearSinkLocked() {
        sink = nil
        sinkOwner = nil
        sinkToken = nil
        epoch &+= 1
        timer?.cancel()
        timer = nil
    }

    func append(_ line: String) {
        guard isEnabled else { return }
        let stamped = RemoteLog.stamp() + " " + RemoteLog.redact(line)
        lock.lock()
        buffer.append(Line(target: route, text: stamped))
        if buffer.count > Self.maxBuffer {
            buffer.removeFirst(buffer.count - Self.maxBuffer)
        }
        let shouldFlush = buffer.count >= 20 && sink != nil
        lock.unlock()
        if shouldFlush { Task { await self.flush() } }
    }

    func flush() async {
        lock.lock()
        guard !buffer.isEmpty, sink != nil else { lock.unlock(); return }
        let myEpoch = epoch
        // 同一 sink 已有落盘在跑：由它循环带走新行，不并发串写。
        guard flushingEpoch != myEpoch else { lock.unlock(); return }
        flushingEpoch = myEpoch
        lock.unlock()
        defer { finishFlush(myEpoch) }

        // 一次落盘流程里只提醒一次清理/轮转失败，避免失败警告自己又生成日志。
        var warned = false
        while true {
            lock.lock()
            // 等待/落盘期间 detach 或换了 sink：这批行不再发，留给下一任 sink。
            guard myEpoch == epoch, sink != nil, !buffer.isEmpty else { lock.unlock(); return }
            let batch = buffer
            buffer.removeAll()
            let sweepNow = !didSweep
            let currentSink = sink!
            lock.unlock()

            var remaining = batch
            if sweepNow {
                var sweepFailed = false
                do {
                    try await currentSink(RemoteLog.sweepCommand())
                    lock.lock()
                    didSweep = true
                    lock.unlock()
                } catch {
                    sweepFailed = true
                }
                guard isCurrent(myEpoch) else { requeue(remaining); return }
                if sweepFailed, !warned {
                    Diagnostics.shared.log(.warn, "调试", "远端日志 清理失败")
                    warned = true
                }
            }

            for group in RemoteLog.grouped(remaining) {
                guard isCurrent(myEpoch) else { requeue(remaining); return }
                let file = Self.directory + "/" + group.target.fileName(day: RemoteLog.day())
                let rotated = await rotate(currentSink, file: file)
                guard isCurrent(myEpoch) else { requeue(remaining); return }
                if !rotated, !warned {
                    Diagnostics.shared.log(.warn, "调试", "远端日志 轮转失败")
                    warned = true
                }

                let payload = group.lines.joined(separator: "\n") + "\n"
                let encoded = Data(payload.utf8).base64EncodedString()
                do {
                    try await currentSink(RemoteLog.appendCommand(file: file, payload: encoded))
                } catch {
                    // 连接失败/交接：未发完的行（含刚失败的这一组）留回缓冲。
                    requeue(remaining)
                    return
                }
                remaining.removeAll { $0.target == group.target }
            }
        }
    }

    /// 当前 sink 仍属于发起落盘的那一代。
    private func isCurrent(_ epoch: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.epoch == epoch && sink != nil
    }

    private func finishFlush(_ epoch: Int) {
        lock.lock()
        if flushingEpoch == epoch { flushingEpoch = nil }
        lock.unlock()
    }

    /// 失败/交接时把没发完的行放回队首，保持先后顺序。
    private func requeue(_ lines: [Line]) {
        guard !lines.isEmpty else { return }
        lock.lock()
        buffer.insert(contentsOf: lines, at: 0)
        if buffer.count > Self.maxBuffer {
            buffer.removeFirst(buffer.count - Self.maxBuffer)
        }
        lock.unlock()
    }

    /// 按目标文件分组；组内保持追加顺序，组间按首次出现顺序。
    private static func grouped(_ lines: [Line]) -> [Group] {
        var order: [RemoteLogTarget] = []
        var map: [RemoteLogTarget: [String]] = [:]
        for line in lines {
            if map[line.target] == nil {
                order.append(line.target)
                map[line.target] = []
            }
            map[line.target]?.append(line.text)
        }
        return order.map { Group(target: $0, lines: map[$0] ?? []) }
    }

    /// 单文件上限：当天文件超过上限时先转存为 `.1`（覆盖旧的 `.1`）。
    private func rotate(_ sink: @escaping (String) async throws -> Void, file: String) async -> Bool {
        do {
            try await sink(RemoteLog.rotateCommand(file: file))
            return true
        } catch {
            return false
        }
    }

    // MARK: - 主机命令（测试直接检查）

    /// 按天清理：删掉超过保留天数的 app / myailab 文件（含轮转出的 `.1`）。
    static func sweepCommand() -> String {
        "if [ -d \"\(directory)\" ]; then "
            + "find \"\(directory)\" -type f \\( -name 'app-*.log*' -o -name 'myailab-*.log*' \\) -mtime +\(keepDays) -delete"
            + "; fi"
    }

    /// 单文件上限：当天文件超过上限时先转存为 `.1`（覆盖旧的 `.1`）。文件或目录不存在时什么也不做。
    static func rotateCommand(file: String) -> String {
        "if [ \"$(stat -c%s \"\(file)\" 2>/dev/null || echo 0)\" -gt \(sizeLimit) ]; then "
            + "mv -f \"\(file)\" \"\(file).1\""
            + "; fi"
    }

    static func appendCommand(file: String, payload: String) -> String {
        "mkdir -p \"\(directory)\" && printf %s '\(payload)' | base64 -d >> \"\(file)\""
    }

    /// token / cookie 一律打码。
    static func redact(_ text: String) -> String {
        var out = text
        for pattern in ["token=[^&\\s]+", "dsh-auth-[^=\\s]+=[^;\\s]+", "cookie[^;\\n]*"] {
            out = out.replacingOccurrences(of: pattern, with: "«redacted»", options: .regularExpression)
        }
        return out
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static func stamp() -> String { stampFormatter.string(from: Date()) }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func day() -> String { dayFormatter.string(from: Date()) }
}

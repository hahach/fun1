/// What the system saw go wrong, kept for the person to hand over.
///
/// Field report: "it just froze", seven seconds after launch, the crash dialog,
/// the feedback arrived at App Store Connect — and the crash log did not. The
/// app itself had no record of anything: there is no crash reporter by design,
/// and the connection log lives in memory and dies with the process. A bug
/// with a witness and no testimony.
///
/// MetricKit is how to have testimony without adding a reporter. The OS keeps
/// the hang and crash diagnostics it already produces — call stacks, the
/// terminating signal, how long the main thread was stuck — and hands them to
/// the app on a later launch. Nothing here transmits anything. Reports are
/// written to Application Support and listed in Diagnostics with a share
/// button, and leave the phone only when a person sends one.

import Foundation
import Observation
#if canImport(MetricKit) && os(iOS)
import MetricKit
#endif

/// One delivered diagnostic payload, on disk.
public struct HealthReport: Identifiable, Equatable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let receivedAt: Date
    public let hangs: Int
    public let crashes: Int
    /// Launches the OS judged too slow — the seven-second kind.
    public let slowLaunches: Int
    /// One line a person can read in a list: "1 hang (6 s)", "crash: SIGKILL".
    public let headline: String
}

/// Receives the OS's diagnostics for this app and keeps them.
@MainActor
@Observable
public final class Health {
    public private(set) var reports: [HealthReport] = []
    private let directory: URL
    /// 读盘实现。生产在后台 detached 执行；测试可注入以控制完成次序。
    private let readReports: @Sendable (URL) async -> [HealthReport]
    /// 每次 `load()` 领一个代次；先发后到的旧读盘不得覆盖新结果。
    @ObservationIgnored private var loadEpoch = 0
    /// The subscriber object the OS holds a reference to. Kept here so it
    /// lives as long as this does.
    private var subscriber: AnyObject?
    /// How many to keep. Each is a few KB; the point is the recent ones.
    private static let keep = 30

    /// - Parameter directory: where reports live. Defaults to Application
    ///   Support; tests pass a temporary one.
    public init(directory: URL? = nil) {
        self.directory = directory ?? Health.defaultDirectory()
        self.readReports = { directory in
            await Task.detached(priority: .utility) { Health.read(directory) }.value
        }
        // 读盘由 RowelApp 的 .task 或 record/remove 触发；init 不另起一次读，
        // 免得启动期多个读盘互相抢代次。报告不会在 init 返回时出现。
    }

    /// 测试入口：不自动读盘，读盘过程由测试控制完成次序（验证旧读盘不覆盖新结果）。
    init(directory: URL, readReports: @escaping @Sendable (URL) async -> [HealthReport]) {
        self.directory = directory
        self.readReports = readReports
    }

    /// Ask the OS to deliver diagnostics. Idempotent.
    ///
    /// Delivery is on the OS's schedule: a crash or hang from this run arrives
    /// on a later launch, sometimes the next day. That is why the list says
    /// "received", not "happened".
    public func start() {
        #if canImport(MetricKit) && os(iOS)
        guard subscriber == nil else { return }
        let bridge = MetricBridge { [weak self] data in
            Task { @MainActor in await self?.record(data) }
        }
        MXMetricManager.shared.add(bridge)
        subscriber = bridge
        #endif
    }

    /// Re-read the directory. The list on screen follows.
    ///
    /// 读盘与解析在后台线程：一目录的报告要逐份读文件再 JSON 解析一遍，
    /// 这些都不该占主线程。只有赋值回主线程。
    public func load() async {
        loadEpoch &+= 1
        let epoch = loadEpoch
        let directory = self.directory
        let readReports = self.readReports
        let loaded = await readReports(directory)
        // 页面 .task、record/remove 会并发读盘：只有最新一次可以落列表，
        // 旧读盘即使最后返回也不覆盖新结果。
        guard epoch == loadEpoch else { return }
        reports = loaded
    }

    /// Keep one payload. Called for each the OS delivers.
    public func record(_ data: Data) async {
        let directory = self.directory
        // 文件名带 8 位随机后缀：同一秒里连收多份 payload 时不再互相覆盖。
        let url = directory.appendingPathComponent(
            "metrickit-\(Health.stamp.string(from: Date()))-\(Health.suffix()).json")
        let written = await Task.detached(priority: .utility) { () -> Bool in
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return (try? data.write(to: url, options: .atomic)) != nil
        }.value
        guard written else { return }
        await load()
        // Oldest past the cap go. `reports` is newest-first.
        for stale in reports.dropFirst(Health.keep) {
            try? FileManager.default.removeItem(at: stale.url)
        }
        if reports.count > Health.keep { await load() }
    }

    public func remove(_ report: HealthReport) async {
        try? FileManager.default.removeItem(at: report.url)
        await load()
    }

    /// 读目录、逐份解析、按收到时间倒序。纯读盘与解析，不碰任何隔离状态，
    /// 因此可以整段在后台线程上跑。
    nonisolated static func read(_ directory: URL) -> [HealthReport] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> HealthReport? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
                return Health.summarize(data, receivedAt: stamp, url: url)
            }
            .sorted { $0.receivedAt > $1.receivedAt }
    }

    /// Read what matters off a payload without depending on every key.
    ///
    /// The JSON is MetricKit's own `jsonRepresentation()`, whose shape has
    /// shifted between iOS releases. Counting the arrays is stable; the
    /// numbers inside them are read where present and skipped where not, so
    /// a payload this code has not seen still lists as "1 hang" rather than
    /// vanishing.
    nonisolated static func summarize(_ data: Data, receivedAt: Date, url: URL) -> HealthReport {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let hangs = root["hangDiagnostics"] as? [[String: Any]] ?? []
        let crashes = root["crashDiagnostics"] as? [[String: Any]] ?? []
        let launches = root["appLaunchDiagnostics"] as? [[String: Any]] ?? []

        var parts: [String] = []
        if !hangs.isEmpty {
            let longest = hangs.compactMap { seconds($0["hangDuration"]) }.max()
            parts.append("\(hangs.count) hang\(hangs.count == 1 ? "" : "s")"
                         + (longest.map { " (\(Int($0.rounded())) s)" } ?? ""))
        }
        if !crashes.isEmpty {
            let reason = crashes.lazy.compactMap { crash -> String? in
                (crash["terminationReason"] as? String)
                    ?? (crash["signal"] as? String)
                    ?? (crash["exceptionType"] as? String)
            }.first
            parts.append("\(crashes.count) crash\(crashes.count == 1 ? "" : "es")"
                         + (reason.map { ": \($0)" } ?? ""))
        }
        if !launches.isEmpty {
            parts.append("\(launches.count) slow launch\(launches.count == 1 ? "" : "es")")
        }
        return HealthReport(
            url: url, receivedAt: receivedAt,
            hangs: hangs.count, crashes: crashes.count, slowLaunches: launches.count,
            headline: parts.isEmpty ? "Diagnostics" : parts.joined(separator: ", "))
    }

    /// MetricKit writes durations as measurements — "6 sec", "1,200 ms" — and
    /// sometimes as bare numbers. Take what can be read.
    private nonisolated static func seconds(_ value: Any?) -> Double? {
        if let number = value as? Double { return number }
        if let dict = value as? [String: Any], let number = dict["value"] as? Double {
            return (dict["unit"] as? String)?.hasPrefix("ms") == true ? number / 1000 : number
        }
        guard let text = value as? String else { return nil }
        let digits = text.replacingOccurrences(of: ",", with: "")
            .prefix { $0.isNumber || $0 == "." }
        guard let number = Double(digits) else { return nil }
        return text.contains("ms") ? number / 1000 : number
    }

    /// 8 位随机十六进制后缀：同一秒内多份 payload 的文件名不撞。
    private static func suffix() -> String {
        String(format: "%08x", UInt32.random(in: UInt32.min ... UInt32.max))
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter
    }()

    private static func defaultDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support.appendingPathComponent("Health", isDirectory: true)
    }
}

#if canImport(MetricKit) && os(iOS)
/// The NSObject MetricKit wants, kept apart so `Health` can stay a plain
/// observable class.
private final class MetricBridge: NSObject, MXMetricManagerSubscriber {
    private let deliver: @Sendable (Data) -> Void

    init(deliver: @escaping @Sendable (Data) -> Void) {
        self.deliver = deliver
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads { deliver(payload.jsonRepresentation()) }
    }

    // Metrics (battery, launch time histograms) are not kept. They say
    // nothing about a freeze, and they are the part of MetricKit that looks
    // like telemetry.
    func didReceive(_ payloads: [MXMetricPayload]) {}
}
#endif

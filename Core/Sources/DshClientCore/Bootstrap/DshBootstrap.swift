import Foundation

/// 换到的 dsh 会话凭据：cookie 名与值。token 用完即弃，不落盘。
public struct DshCredentials: Equatable, Sendable {
    public let cookieName: String
    public let cookieValue: String

    public init(cookieName: String, cookieValue: String) {
        self.cookieName = cookieName
        self.cookieValue = cookieValue
    }
}

/// 一次解析的结果：隧道该指向哪个端口，以及按新到旧排好的候选 token。
public struct DshTarget: Equatable, Sendable {
    public let port: Int
    public let candidates: [LaunchURL]

    public init(port: Int, candidates: [LaunchURL]) {
        self.port = port
        self.candidates = candidates
    }
}

public enum BootstrapError: Error, Equatable {
    case noLaunchURL
    case notAuthorized(status: Int)
    case noCookie
    /// 网络层失败：换 token 无用，要重建隧道。
    case tunnelUnreachable(reason: String)

    public var isTunnelProblem: Bool {
        if case .tunnelUnreachable = self { return true }
        return false
    }
}

extension BootstrapError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noLaunchURL:
            return "主机上找不到带 token 的启动 URL（dsh-web 没在跑？）"
        case .notAuthorized(let status):
            return "候选 token 全被拒（HTTP \(status)）"
        case .noCookie:
            return "换到了 token 但没拿到 dsh-auth cookie"
        case .tunnelUnreachable(let reason):
            return "隧道不通：\(reason)"
        }
    }
}

/// 凭据链路：SSH exec 取启动 URL → 隧道内取 \`dsh-auth-*\` cookie。
///
/// 候选按来源分级：主机自己认定的当前实例（\`dsh-web url\`）在最前，其次 journald、
/// 最后 \`~/.dsh/dsh-web.log\`；各来源内部按新到旧。旧 token 只会得到 401，
/// 因此 401 视为「这条候选过期」继续下一条；网络层失败计入总配额，不因单条超时就判隧道死。
public enum DshBootstrap {
    public static let cookiePrefix = "dsh-auth-"
    /// 日志里没有端口时的兜底（dsh-web 默认 3080）。
    public static let fallbackPort = 3080
    /// 最多试几条候选：权威源一条 + 两个来源各一条兜底。
    public static let maxCandidates = 3
    /// 全部候选合计最多容忍几次网络层失败：够「同一条重试一次 + 换下一条」，
    /// 又不至于在死隧道上把每条候选都等满超时。
    public static let maxNetworkFailures = 3
    /// SSH exec 取候选的总等待上限（秒）：远端命令挂住时不能把连接页永久卡在解析阶段。
    static let resolveTimeout: TimeInterval = 10

    /// 解析主机输出：端口取排最前的候选，候选按来源分级后新到旧、按 token 去重。
    public static func resolve(
        runner: CommandRunner,
        onAttempt: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> DshTarget {
        try await resolve(runner: runner, onAttempt: onAttempt, timeout: resolveTimeout)
    }

    /// 带显式超时的解析入口（测试与特殊调用方用）。取消与超时都会原样抛给调用方，
    /// 超时不是 `tunnelUnreachable`。
    static func resolve(
        runner: CommandRunner,
        onAttempt: @escaping @Sendable (String) -> Void = { _ in },
        timeout: TimeInterval
    ) async throws -> DshTarget {
        try OperationCancellation.checkCancelled()
        let output = try await TimeoutRace.run(operation: "解析 dsh 目标", timeout: timeout) {
            try await runner.run(DshCommands.launchURLCandidates)
        }
        try OperationCancellation.checkCancelled()
        let all = LaunchURL.parseAll(from: output)
        guard !all.isEmpty else { throw BootstrapError.noLaunchURL }

        var seen = Set<String>()
        var groups: [[LaunchURL]] = []
        // 来源之间按权威性，来源内部按新到旧；跨来源重复 token 归更高优先级的来源。
        for source in [LaunchURL.Source.authoritative, .journal, .logFile, .unknown] {
            var urls: [LaunchURL] = []
            for url in all.filter({ $0.source == source }).reversed() where seen.insert(url.token).inserted {
                urls.append(url)
            }
            if !urls.isEmpty { groups.append(urls) }
        }
        // 先给每个来源保底保留最新一条，再按来源优先级/新到旧补足剩余名额：
        // 不能让 journald 的多条把 logFile 等其它来源整个挤掉。
        var chosenTokens = Set<String>()
        var chosenCount = 0
        for group in groups where chosenCount < maxCandidates {
            if let first = group.first, chosenTokens.insert(first.token).inserted {
                chosenCount += 1
            }
        }
        for group in groups where chosenCount < maxCandidates {
            for url in group where chosenCount < maxCandidates {
                if chosenTokens.insert(url.token).inserted {
                    chosenCount += 1
                }
            }
        }
        // 输出保持「来源优先级 + 来源内新到旧」顺序（首条仍决定端口）。
        var picked: [LaunchURL] = []
        for group in groups {
            for url in group where chosenTokens.contains(url.token) {
                picked.append(url)
            }
        }

        guard let newest = picked.first else { throw BootstrapError.noLaunchURL }
        let port = newest.port > 0 ? newest.port : fallbackPort
        onAttempt("日志 \(all.count) 条启动 URL → 端口 \(port)，候选 \(picked.count) 条")
        return DshTarget(port: port, candidates: picked)
    }

    public static func run(
        runner: CommandRunner,
        fetcher: HTTPFetching,
        localPort: Int,
        onAttempt: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> DshCredentials {
        let target = try await resolve(runner: runner, onAttempt: onAttempt)
        return try await run(
            fetcher: fetcher,
            localPort: localPort,
            candidates: target.candidates,
            onAttempt: onAttempt
        )
    }

    public static func run(
        fetcher: HTTPFetching,
        localPort: Int,
        candidates: [LaunchURL],
        onAttempt: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> DshCredentials {
        try OperationCancellation.checkCancelled()
        guard !candidates.isEmpty else { throw BootstrapError.noLaunchURL }

        var lastStatus = 0
        var networkFailures = 0
        var lastReason = ""

        for (index, candidate) in candidates.enumerated() {
            try OperationCancellation.checkCancelled()
            let label = "候选 \(index + 1)（\(candidate.source == .unknown ? "未知来源" : sourceLabel(candidate.source))）"
            // 同一条候选最多两次：首次超时可能是隧道刚建好的抖动。
            for attempt in 1...2 {
                try OperationCancellation.checkCancelled()
                do {
                    let result = try await fetcher.get(candidate.tunnelled(localPort: localPort))
                    try OperationCancellation.checkCancelled()
                    lastStatus = result.status
                    if (200..<400).contains(result.status), let credentials = cookie(from: result.setCookie) {
                        try OperationCancellation.checkCancelled()
                        onAttempt("\(label)：成功")
                        return credentials
                    }
                    onAttempt("\(label)：HTTP \(result.status)\(result.status == 401 || result.status == 403 ? "（token 过期）" : "")")
                    break
                } catch {
                    // 任务取消不是网络失败：不计数、不重试、不报成隧道不通。
                    if OperationCancellation.isCancellation(error) || Task.isCancelled {
                        throw CancellationError()
                    }
                    networkFailures += 1
                    // 带上是哪一层失败：超时 / 连接被重置 / ATS 拦下，三种处置完全不同。
                    lastReason = describe(error)
                    onAttempt("\(label) 第 \(attempt) 次：无响应（\(lastReason)）")
                    if networkFailures >= maxNetworkFailures {
                        throw BootstrapError.tunnelUnreachable(reason: "连续 \(networkFailures) 次请求无响应，最后一次：\(lastReason)")
                    }
                    if attempt == 1 {
                        // 睡眠被取消时直接抛 CancellationError，不能吞掉后继续下一轮。
                        try await Task.sleep(nanoseconds: 300_000_000)
                    }
                }
            }
        }
        try OperationCancellation.checkCancelled()
        if lastStatus == 401 || lastStatus == 403 {
            throw BootstrapError.notAuthorized(status: lastStatus)
        }
        if networkFailures > 0, lastStatus == 0 {
            throw BootstrapError.tunnelUnreachable(reason: "候选全部无响应，最后一次：\(lastReason)")
        }
        throw BootstrapError.noCookie
    }

    /// 用保存的 cookie 探一次根路径：2xx/3xx 视为仍有效，401/403 或网络失败都交给
    /// 调用方退回「取 token 换 cookie」。取消原样传播，不能把取消当成失效。
    public static func reuse(
        fetcher: HTTPFetching,
        localPort: Int,
        credentials: DshCredentials,
        timeout: TimeInterval = 3
    ) async throws -> Bool {
        try OperationCancellation.checkCancelled()
        guard !credentials.cookieName.isEmpty, !credentials.cookieValue.isEmpty,
              let url = URL(string: "http://127.0.0.1:\(localPort)/") else { return false }
        do {
            let result = try await fetcher.get(
                url,
                cookie: "\(credentials.cookieName)=\(credentials.cookieValue)",
                timeout: timeout
            )
            try OperationCancellation.checkCancelled()
            return (200..<400).contains(result.status)
        } catch {
            if OperationCancellation.isCancellation(error) || Task.isCancelled {
                throw CancellationError()
            }
            return false
        }
    }

    /// 失败原因带上错误域与码：iOS 上 ATS 拦截、连接被对端关闭、读超时的表现都是「没有响应」。
    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(error.localizedDescription)（\(nsError.domain) \(nsError.code)）"
    }

    static func sourceLabel(_ source: LaunchURL.Source) -> String {
        switch source {
        case .authoritative: return "主机当前实例"
        case .journal: return "journald"
        case .logFile: return "dsh-web.log"
        case .unknown: return "未知来源"
        }
    }

    static func cookie(from setCookie: [String]) -> DshCredentials? {
        for line in setCookie {
            let pair = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let name = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix(cookiePrefix), !value.isEmpty {
                return DshCredentials(cookieName: name, cookieValue: value)
            }
        }
        return nil
    }
}

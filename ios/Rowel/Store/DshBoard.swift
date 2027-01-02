import Foundation
import DshClientCore

/// DshBoard 需要的传输面：Harness 的 call/open、重连入口与主机端点。
/// 抽出来只为了测试能注入假传输；生产实现就是 `DshTransport`。
protocol DshBoardTransport: HarnessTransport {
    /// 通知里用的主机名，以及缓存分主机用的键（`host:port`）。
    var host: String { get }
    var hostKey: String { get }
    /// 传输是否已被用户断开/停止：停止后不再调用或退避重试。
    var isStopped: Bool { get }
    /// 连接类型：只有 DSH 连接支持 `session/state` 与子代理目录。
    var connectionKind: ConnectionKind { get }
    func refresh(trigger: String) async throws
}

extension DshTransport {
    var host: String { dshSession.endpoint.host }
    var hostKey: String { DraftStore.hostKey(for: dshSession.endpoint) }
}

/// 一条连接上的共享状态：会话全集、工作区、归档集，以及**全局**的待批准与待回答。
///
/// 列表页与每个会话页都读它。之所以放在这里：人常常停在列表上，而 dsh 的 `$events`
/// 一条连接开一份就够——两处各自开流会互相抢答案。
@MainActor
final class DshBoard: ObservableObject {
    @Published private(set) var sessions: [SessionSummary] = []
    @Published private(set) var workspaces: [Workspace] = []
    @Published private(set) var archived: Set<String> = []
    /// 置顶的会话 id，按机器给的顺序（最近置顶在前）。
    @Published private(set) var pinned: [String] = []
    @Published private(set) var pending: [ApprovalRequest] = []
    @Published private(set) var questions: [QuestionRequest] = []
    @Published private(set) var errorText: String?
    @Published private(set) var loading = false
    /// 连接状态：列表页据此显示「正在重连／网络不可用」。
    @Published private(set) var link: DshLinkState = .ok
    /// 最近一次列表读完的时刻：下拉刷新有没有生效，看这一行就够。
    @Published private(set) var refreshedAt: Date?

    /// 需要打断人的事件：由持有 notifier 的视图装配，ObservableObject 不读环境值。
    enum InterruptKind {
        case approval(ApprovalRequest)
        case question(QuestionRequest)
    }
    /// 参数依次是种类、主机名、会话标题；@MainActor 与 board/notifier 对齐。
    var onInterrupt: (@MainActor (InterruptKind, String, String) -> Void)?

    private let transport: any DshBoardTransport
    /// 本连接的主机键（`host:port`），列表/工作区缓存按它分目录。
    private let hostKey: String
    private var clientId: String?
    private var pump: Task<Void, Never>?
    /// 泵的代次：任务收尾时只清掉自己那一代的句柄，不碰后来者。
    private var pumpEpoch = 0
    private var workspacePump: Task<Void, Never>?
    private var workspacePumpEpoch = 0
    /// 列表载入单飞：连接自愈的回调与用户下拉可能同时触发。
    private var loadTask: Task<Void, Never>?
    /// myAILab 自动标题写回期间续拉列表；title_pending 清零即停。
    private var titlePollTask: Task<Void, Never>?
    /// 载入代次：用户主动刷新会取消旧任务，旧任务收尾时不能把新任务的句柄清掉。
    private var loadEpoch = 0
    /// 列表失败的退避：连续失败时 1s、2s、4s……上限 30s；成功即清零。
    private let listBackoff: RetryBackoff
    private var listBackoffState = RetryBackoffState()
    /// 这一轮持续失败的起点：重建闸门按它算「至少失败 60 秒」。
    private var listFirstFailureAt: Date?
    /// 下一次允许再打 session/list 的时刻；恢复观察者也走这个窗口，避免恢复瞬间连打。
    private var listNextAttemptAt: Date?
    private var recoveryObserver: NSObjectProtocol?
    private var networkLostObserver: NSObjectProtocol?
    private var recoveringObserver: NSObjectProtocol?
    private var degradedObserver: NSObjectProtocol?
    /// `groups` 的缓存：会话/工作区/归档/置顶/可见空白任一变化时置 nil。
    private var cachedGroups: [DshGroup]?

    convenience init(transport: any DshBoardTransport) {
        self.init(transport: transport, listBackoff: RetryBackoff())
    }

    /// 测试可注入重试策略；生产走上面的 `init(transport:)`。
    init(transport: any DshBoardTransport, listBackoff: RetryBackoff) {
        self.transport = transport
        self.hostKey = transport.hostKey
        self.listBackoff = listBackoff
        // 先铺上次的列表与分组：进 App 不再先看到「归档（0）」。
        if let cached = BoardCache.loadSessions(host: hostKey) {
            sessions = (cached["items"]?.arrayValue ?? []).compactMap(SessionSummary.init)
        }
        if let cached = BoardCache.loadWorkspaces(host: hostKey) {
            // 缓存可能是别的设备上更早的归档集（已取消归档的会话还在里面）：
            // 启动只铺列表，不拿它清阅读记忆；等机器报告「新增归档」再清。
            applyWorkspaces(cached, forgetNewlyArchived: false)
        }
        // 断网提示：恢复后的自愈重拉会把它清掉。
        networkLostObserver = NotificationCenter.default.addObserver(
            forName: .dshTransportNetworkLost, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.link = .offline
                self?.errorText = "网络已断开，恢复后将自动重连"
            }
        }
        // 长流静默/断开后的退避重连：RPC 这时往往还能通，只有这条通知能让界面说出真相。
        recoveringObserver = NotificationCenter.default.addObserver(
            forName: .dshTransportRecovering, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.link != .offline else { return }
                self.link = .reconnecting
            }
        }
        // 降级态（SSH 通、dsh 未就绪）：列表页显示降级终态，等用户自救或恢复。
        degradedObserver = NotificationCenter.default.addObserver(
            forName: .dshTransportDegraded, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.link = .degraded
            }
        }
        // 连接自愈（轻量重连或整栈重建）后清掉上一次失败留下的红字并重拉列表。
        recoveryObserver = NotificationCenter.default.addObserver(
            forName: .dshTransportRecovered, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.link = .ok
                // $events 泵可能在断链时随流结束而自清，恢复后先补上（幂等）。
                self.startEvents()
                // workspace/follow 同理：断链后泵已自清，不重启会一直停在旧的工作区/
                // 归档/置顶，直到别的操作触发重拉。
                self.restartWorkspaces()
                if self.errorText != nil { await self.load() }
            }
        }
    }

    deinit {
        titlePollTask?.cancel()
        if let recoveryObserver { NotificationCenter.default.removeObserver(recoveryObserver) }
        if let networkLostObserver { NotificationCenter.default.removeObserver(networkLostObserver) }
        if let recoveringObserver { NotificationCenter.default.removeObserver(recoveringObserver) }
        if let degradedObserver { NotificationCenter.default.removeObserver(degradedObserver) }
    }

    /// 主列表：去掉子代理（它们挂在父会话下）、归档与空白会话。
    var listSessions: [SessionSummary] {
        sessions.filter { session in
            !session.isSubagent && !archived.contains(session.id) && !session.blank
        }
    }

    var archivedSessions: [SessionSummary] {
        sessions.filter { archived.contains($0.id) }.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 置顶区：机器给的顺序，去掉已归档的。
    var pinnedSessions: [SessionSummary] {
        pinned.compactMap { id in listSessions.first { $0.id == id } }
    }

    func pin(_ sessionId: String) async {
        do {
            try await Harness(transport: transport).pin(sessionId: sessionId)
            pinned.removeAll { $0 == sessionId }
            pinned.insert(sessionId, at: 0)
            invalidateGroups()
        } catch {
            report(error)
        }
    }

    func unpin(_ sessionId: String) async {
        do {
            try await Harness(transport: transport).unpin(sessionId: sessionId)
            pinned.removeAll { $0 == sessionId }
            invalidateGroups()
        } catch {
            report(error)
        }
    }

    /// 分组：两级都沿用桌面侧的手工顺序。
    ///
    /// dsh 给工作区与「工作区里的会话」都维护手工顺序（`sessionIds` 就是那个顺序，
    /// 拖动时机器再推 `order` 增量），所以这里不按活动时间重排；只有不在任何工作区
    /// ledger 里、靠 cwd 归过来的会话，才按最近活动排在组尾。
    var groups: [DshGroup] {
        if let cachedGroups { return cachedGroups }
        let made = buildGroups()
        cachedGroups = made
        return made
    }

    /// 按 id/工作目录建索引一次构图，结果按 board 状态缓存。
    private func buildGroups() -> [DshGroup] {
        let pinnedSet = Set(pinned)
        let visible = listSessions.filter { !pinnedSet.contains($0.id) }
        var byId: [String: SessionSummary] = [:]
        var cwdBuckets: [String: [SessionSummary]] = [:]
        for session in visible {
            if byId[session.id] == nil { byId[session.id] = session }
            if let cwd = session.cwd, !cwd.isEmpty {
                cwdBuckets[WorkspacePlacement.canonical(cwd), default: []].append(session)
            }
        }
        var claimed: Set<String> = []
        var made: [DshGroup] = []
        for workspace in workspaces {
            var members: [SessionSummary] = []
            for id in workspace.sessionIds {
                guard !claimed.contains(id), let match = byId[id] else { continue }
                claimed.insert(id)
                members.append(match)
            }
            if let path = workspace.path, !path.isEmpty {
                let wanted = WorkspacePlacement.canonical(path)
                var loose: [SessionSummary] = []
                for session in cwdBuckets[wanted] ?? [] where !claimed.contains(session.id) {
                    claimed.insert(session.id)
                    loose.append(session)
                }
                members.append(contentsOf: loose.sorted { $0.updatedAt > $1.updatedAt })
            }
            guard !members.isEmpty else { continue }
            made.append(DshGroup(id: workspace.id, title: workspace.displayTitle, sessions: members))
        }
        let loose = visible.filter { !claimed.contains($0.id) }.sorted { $0.updatedAt > $1.updatedAt }
        if !loose.isEmpty {
            made.append(DshGroup(id: "rowel.ungrouped", title: "未分组", sessions: loose))
        }
        return made
    }

    /// 会话、工作区、归档、置顶或可见空白任一变化时调用。
    private func invalidateGroups() {
        cachedGroups = nil
    }

    /// 某个会话的直接子代理会话，按最近活动排。
    func children(of parentId: String) -> [SessionSummary] {
        sessions.filter { $0.isSubagent && $0.parentSessionId == parentId }.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 子代理列表：名称与模式以父会话的 `subagentCatalog` 为准，按 id 对接 board 的会话行
    /// 取得导航目标、running 与 updatedAt。
    ///
    /// - catalog 为 nil：还没取到（或取失败），退回 board 的会话行，名称只按模式文案，
    ///   不显示 cwd 目录名。
    /// - catalog 条目没有对应会话行：仍保留这一行（不可导航），running 用 catalog 侧的值。
    func subagentRows(catalog: [SubagentChild]?, parentId: String) -> [DshSubagentRow] {
        guard let catalog else {
            return children(of: parentId).map { DshSubagentRow(child: nil, session: $0) }
        }
        return catalog.map { child in
            DshSubagentRow(
                child: child,
                session: sessions.first { $0.id == child.id }
            )
        }
    }

    /// DSH 的会话实时状态（`session/state`）：只在 DSH 连接上查，失败返回 nil。
    func liveState(sessionId: String) async -> SessionLiveState? {
        guard transport.connectionKind == .dsh else { return nil }
        do {
            return try await Harness(transport: transport).state(sessionId: sessionId)
        } catch {
            return nil
        }
    }

    func approvals(for sessionId: String) -> [ApprovalRequest] {
        pending.filter { $0.sessionId == sessionId }
    }

    func questions(for sessionId: String) -> [QuestionRequest] {
        questions.filter { $0.sessionId == sessionId }
    }

    /// 该工作区里现成可复用的空白会话：dsh 只在客户端显式给 `sessionId` 时复用，
    /// 不给就每点新建一条。
    /// 正在跑、子代理会话、有父会话的候选都不可复用；交给 dsh 自行新建。
    func blankSession(inWorkspacePath path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return sessions.first { session in
            session.blank
                && !archived.contains(session.id)
                && session.cwd == path
                && !session.isSubagent
                && !session.running
                && session.parentSessionId == nil
        }?.id
    }

    /// 没有工作区概念的后端可复用的空白会话：不限 cwd。
    /// 与 `blankSession(inWorkspacePath:)` 同一组条件，只是不按目录筛。
    func reusableBlankSession() -> String? {
        sessions.first { session in
            session.blank
                && !archived.contains(session.id)
                && !session.isSubagent
                && !session.running
                && session.parentSessionId == nil
        }?.id
    }

    /// 重开 `workspace/follow`：桌面侧改了顺序/归档时，手动刷新与回前台都要拿一份新 baseline。
    func restartWorkspaces() {
        workspacePump?.cancel()
        workspacePump = nil
        startWorkspaces()
    }

    /// 新建会话的本地摘要：只给导航用，不插进列表。
    ///
    /// 插进 sessions 会留下一条刷新也删不掉的行（它躲过 blank 过滤）——
    /// 所以列表始终以 session/list 为准，这里只按同一形状造一份给 destination 用。
    func blankSummary(_ sessionId: String, cwd: String?) -> SessionSummary? {
        var fields: [String: JSONValue] = [
            "sessionId": .string(sessionId),
            "blank": .bool(true),
            "running": .bool(false),
            "updatedAt": .number(Date().timeIntervalSince1970 * 1000),
        ]
        if let cwd { fields["cwd"] = .string(cwd) }
        return SessionSummary(.object(fields))
    }
    /// 改名先落到本地：`session/list` 的 projection 有一拍延迟，界面不该等它。
    func applyTitle(_ title: String, to sessionId: String) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].title = title
        invalidateGroups()
    }

    /// 清掉上一次失败留下的红字（下拉刷新成功、连接自愈后都走它）。
    func clearError() { errorText = nil }

    func report(_ error: Error) {
        errorText = DshBoard.message(error)
        Diagnostics.shared.log(.fail, "界面", errorText ?? "")
    }

    /// 一行能读的错误：`NSError` 的 `debugDescription` 是一长串，界面上放不下。
    nonisolated static func message(_ error: Error) -> String {
        if let described = (error as? LocalizedError)?.errorDescription, !described.isEmpty { return described }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)：\(ns.localizedDescription)"
    }

    // MARK: - 载入

    /// 读一次列表。
    /// - Parameter userInitiated: 用户下拉刷新为 true：清掉退避窗口并取消正在等待的旧载入，
    ///   只尝试一次，失败立即报错；后续重试交给退避窗口内的后台载入。
    ///   连接自愈/回前台的调用保持 false，仍受退避保护。
    func load(userInitiated: Bool = false) async {
        if userInitiated {
            // 主动刷新不该被最多 30 秒的退避窗口挡住；旧任务可能正在睡，直接取消。
            loadTask?.cancel()
            loadTask = nil
            listNextAttemptAt = nil
            listBackoffState.reset()
            listFirstFailureAt = nil
        } else if let inFlight = loadTask {
            await inFlight.value
            return
        }
        loadEpoch += 1
        let epoch = loadEpoch
        let task = Task { @MainActor in await self.performLoad(epoch: epoch, userInitiated: userInitiated) }
        loadTask = task
        await task.value
        // 旧任务（被用户刷新取消的那一代）收尾时不能把新任务的句柄清掉。
        if epoch == loadEpoch { loadTask = nil }
    }

    private func performLoad(epoch: Int, userInitiated: Bool) async {
        loading = true
        // 被用户刷新取消的旧任务收尾时不能把新任务的 loading 关掉。
        defer { if epoch == loadEpoch { loading = false } }

        var lastError: Error?
        var attemptsThisLoad = 0
        var didRefreshThisLoad = false
        while !Task.isCancelled {
            guard !transport.isStopped else { return }
            // 还在上一轮失败的退避窗口里：等窗口过去，不在恢复/下拉的瞬间再打一发。
            if !userInitiated, let next = listNextAttemptAt {
                let wait = next.timeIntervalSinceNow
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    guard !Task.isCancelled, !transport.isStopped else { return }
                }
                listNextAttemptAt = nil
            }

            do {
                let raw = try await transport.call("session/list", .object(["_request": .emptyObject]))
                // 用户主动刷新可能已经取消了这一代：结果回来时不要再覆盖新载入的状态。
                guard !Task.isCancelled, !transport.isStopped else { return }
                sessions = (raw["items"]?.arrayValue ?? []).compactMap(SessionSummary.init)
                invalidateGroups()
                BoardCache.saveSessions(raw, host: hostKey)
                errorText = nil
                refreshedAt = Date()
                listBackoffState.reset()
                listFirstFailureAt = nil
                listNextAttemptAt = nil
                scheduleTitlePollIfNeeded()
                return
            } catch {
                // 被用户主动刷新取消的旧任务：不要再写退避/错误状态，交给新任务。
                guard !Task.isCancelled, !transport.isStopped else { return }
                lastError = error
                attemptsThisLoad += 1
                let now = Date()
                if listFirstFailureAt == nil { listFirstFailureAt = now }
                let delay = listBackoffState.recordFailure(using: listBackoff)
                listNextAttemptAt = now.addingTimeInterval(delay)
                if DshLog.connection {
                    Diagnostics.shared.log(.warn, "界面", "列表退避 第\(listBackoffState.attempt)次 延迟=\(String(format: "%.1fs", delay)) 原因=\(DshBoard.message(error))")
                }

                // 用户下拉刷新只打一次：失败立刻把错误交回界面，不把转圈拖到几十秒；
                // 退避窗口照常记下，后台载入（恢复/回前台）仍按它限速。
                if userInitiated {
                    report(error)
                    return
                }

                // 只有“连续失败且已持续至少 60 秒”才重建一次传输；重建完也必须再等退避，
                // 不能刚换完连接就立刻再打。
                let first = listFirstFailureAt ?? now
                let sustained = listBackoffState.attempt >= ListLoadPolicy.refreshAfterFailures
                    && now.timeIntervalSince(first) >= ListLoadPolicy.refreshAfterSeconds
                if sustained && !didRefreshThisLoad {
                    guard !transport.isStopped else { return }
                    didRefreshThisLoad = true
                    Diagnostics.shared.log(.warn, "界面", "列表连续失败，重建传输后仍按退避重试")
                    do {
                        try await transport.refresh(trigger: "列表持续失败")
                    } catch {
                        Diagnostics.shared.log(.warn, "界面", "列表重建失败：\(DshBoard.message(error))")
                    }
                    guard !Task.isCancelled, !transport.isStopped else { return }
                    let after = listBackoff.delay(forAttempt: max(1, listBackoffState.attempt))
                    listNextAttemptAt = Date().addingTimeInterval(after)
                }

                if attemptsThisLoad >= ListLoadPolicy.maxAttempts {
                    report(error)
                    if let lastError, DshBoard.message(lastError) != DshBoard.message(error) {
                        Diagnostics.shared.log(.warn, "界面", "首次失败：\(DshBoard.message(lastError))")
                    }
                    return
                }
            }
        }
    }

    /// myAILab 自动标题在首轮 done 之后异步写回；列表行带 titlePending 时继续拉，
    /// 直到服务端 title_pending 清零。最多 60 秒，避免服务端任务卡住时无限轮询。
    private func scheduleTitlePollIfNeeded() {
        guard sessions.contains(where: { $0.titlePending }) else { return }
        guard titlePollTask == nil else { return }
        titlePollTask = Task { [weak self] in
            defer { self?.titlePollTask = nil }
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                guard !self.transport.isStopped else { return }
                if !self.sessions.contains(where: { $0.titlePending }) { return }
                await self.load()
                if !self.sessions.contains(where: { $0.titlePending }) { return }
            }
        }
    }
    /// 常驻 `workspace/follow`：baseline 定分组与归档/置顶集，后续变更按 upsert/remove/order/archived/pinned 帧增量应用。
    func startWorkspaces() {
        guard workspacePump == nil else { return }
        workspacePumpEpoch += 1
        let epoch = workspacePumpEpoch
        // 传输层只活到这条流结束：不把 board 自己带进整个循环。
        let transport = self.transport
        workspacePump = Task { [weak self] in
            let stream = await Harness(transport: transport).followWorkspaces()
            do {
                for try await item in stream.items {
                    guard let self else { return }
                    // 重启后旧泵即使还拿到已缓冲的帧也不许再改状态：取消/换代即作废。
                    guard !Task.isCancelled, self.workspacePumpEpoch == epoch else { break }
                    self.consumeWorkspace(item)
                }
            } catch {
                // 老版本 dsh 没有这个流：列表退回不分组，不算错误。
            }
            if let self, self.workspacePumpEpoch == epoch { self.workspacePump = nil }
        }
    }

    private func applyWorkspaces(_ value: JSONValue, forgetNewlyArchived: Bool = true) {
        BoardCache.saveWorkspaces(value, host: hostKey)
        workspaces = (value["items"]?.arrayValue ?? []).compactMap(Workspace.init)
        let previous = archived
        archived = Set((value["archivedSessionIds"]?.arrayValue ?? []).compactMap { $0.stringValue })
        pinned = (value["pinnedSessionIds"]?.arrayValue ?? []).compactMap { $0.stringValue }
        if forgetNewlyArchived {
            forgetReadingMemory(for: archived.subtracting(previous))
        }
        invalidateGroups()
    }

    /// 增量：baseline 与 replace 带全集，其余按 type 分别应用。
    private func consumeWorkspace(_ item: JSONValue) {
        switch item["type"]?.stringValue {
        case "baseline", "replace":
            applyWorkspaces(item["value"] ?? .emptyObject)
        case "upsert":
            guard let view = item["workspace"].flatMap(Workspace.init) else { return }
            if let index = workspaces.firstIndex(where: { $0.id == view.id }) {
                workspaces[index] = view
            } else {
                workspaces.append(view)
            }
            invalidateGroups()
        case "remove":
            guard let id = item["workspaceId"]?.stringValue else { return }
            workspaces.removeAll { $0.id == id }
            invalidateGroups()
        case "order":
            // 桌面侧拖过的顺序：按 ids 重排，没提到的追加在后面。
            let ids = (item["workspaceIds"]?.arrayValue ?? []).compactMap { $0.stringValue }
            guard !ids.isEmpty else { return }
            let byId = Dictionary(workspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            workspaces = ids.compactMap { byId[$0] } + workspaces.filter { !ids.contains($0.id) }
            invalidateGroups()
        case "archived":
            let previous = archived
            archived = Set((item["archivedSessionIds"]?.arrayValue ?? []).compactMap { $0.stringValue })
            forgetReadingMemory(for: archived.subtracting(previous))
            invalidateGroups()
        case "pinned":
            pinned = (item["pinnedSessionIds"]?.arrayValue ?? []).compactMap { $0.stringValue }
            invalidateGroups()
        default:
            break
        }
    }

    // MARK: - 审批与提问

    /// 消费 `$events`：`ready` 记下 clientId，`waterfall` 收集待回答，`cancel` 撤下。
    func startEvents() {
        guard pump == nil else { return }
        pumpEpoch += 1
        let epoch = pumpEpoch
        // 传输层只活到这条流结束：不把 board 自己带进整个循环。
        let transport = self.transport
        pump = Task { [weak self] in
            let harness = Harness(transport: transport)
            let stream = await harness.events()
            do {
                for try await item in stream.items {
                    guard let self else { return }
                    self.consume(item)
                }
            } catch {
                // 流断了：待回答随连接失效，重连后由 Host 重新推送。
            }
            guard let self else { return }
            self.pending = []
            self.questions = []
            if self.pumpEpoch == epoch { self.pump = nil }
        }
    }

    private func consume(_ item: JSONValue) {
        switch item["type"]?.stringValue {
        case "ready":
            clientId = item["clientId"]?.stringValue
            pending = []
            questions = []
        case "cancel":
            guard let id = item["eventId"]?.stringValue else { return }
            pending.removeAll { $0.id == id }
            questions.removeAll { $0.id == id }
        case "waterfall":
            guard let eventId = item["eventId"]?.stringValue,
                  let clientId,
                  let agentId = item["agentId"]?.stringValue else { return }
            // 子代理以自己的名义提问；卡片放到长父会话里，因为人正看着那里。
            // 作答指名的仍是请求号，故照样能送达子代理。
            let sessionId = owner(of: agentId)
            let request = item["request"] ?? .emptyObject
            switch item["event"]?.stringValue {
            case "approval/request":
                let approval = ApprovalRequest(
                    id: eventId,
                    clientId: clientId,
                    sessionId: sessionId,
                    approvalId: request["callId"]?.stringValue ?? "",
                    toolName: request["toolName"]?.stringValue ?? "工具调用",
                    reason: request.path("displayReason", "en")?.stringValue ?? request["reason"]?.stringValue,
                    at: Date()
                )
                pending.removeAll { $0.id == eventId }
                pending.append(approval)
                onInterrupt?(.approval(approval), transport.host, notificationTitle(for: sessionId))
            case "user-questions/request":
                let items = (request["questions"]?.arrayValue ?? []).compactMap(QuestionItem.init(json:))
                guard !items.isEmpty else { return }
                let question = QuestionRequest(id: eventId, clientId: clientId, sessionId: sessionId, items: items, at: Date())
                questions.removeAll { $0.id == eventId }
                questions.append(question)
                onInterrupt?(.question(question), transport.host, notificationTitle(for: sessionId))
            default:
                break
            }
        default:
            break
        }
    }

    /// 通知里的会话标题：board 里有就取显示标题，没有就退回 id 末 6 位。
    private func notificationTitle(for sessionId: String) -> String {
        sessions.first { $0.id == sessionId }?.displayTitle ?? String(sessionId.suffix(6))
    }

    /// 子代理的请求记到它所在的主会话上：只沿 `isSubagent` 的行按 `parentSessionId`
    /// 走到顶；fork 也有 `parentSessionId`，但它是普通会话，不能被算进祖先。
    private func owner(of sessionId: String) -> String {
        var current = sessionId
        var guardCount = 0
        while let row = sessions.first(where: { $0.id == current }),
              row.isSubagent,
              let parent = row.parentSessionId,
              guardCount < 8 {
            current = parent
            guardCount += 1
        }
        return current
    }

    func stopEvents() {
        pump?.cancel()
        pump = nil
        pending = []
        questions = []
    }

    /// 把一条会话归档：机器只把它从分组面藏起来，日志还在。
    func archive(_ sessionId: String) async {
        do {
            try await Harness(transport: transport).archive(sessionId: sessionId)
            archived.insert(sessionId)
            pinned.removeAll { $0 == sessionId }
            forgetReadingMemory(for: [sessionId])
            invalidateGroups()
        } catch {
            report(error)
        }
    }

    /// 归档的会话不再保留阅读记忆：位置记录与内存里的会话窗口都删掉。
    /// 取消归档后不恢复旧位置，再进入按最新内容从头（落底）。
    /// 只对「这一拍新增归档」的会话调用：启动缓存的旧归档集不清（可能早已取消归档），
    /// 重复的 baseline 也不反复遍历整份归档集。磁盘上的最新页快照缓存保留（取消归档进场不白屏）。
    private func forgetReadingMemory(for ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            ConversationWindowStore.shared.remove(host: hostKey, sessionId: id)
            ConversationPositionStore.remove(sessionId: id, host: hostKey)
        }
    }

    /// 把一条归档会话放回列表。
    func unarchive(_ sessionId: String) async {
        do {
            try await Harness(transport: transport).unarchive(sessionId: sessionId)
            archived.remove(sessionId)
            invalidateGroups()
            await load()
        } catch {
            report(error)
        }
    }

    /// - Returns: 是否成功送达；失败时请求仍留在待处理集合里，可重试。
    @discardableResult
    func answer(_ request: ApprovalRequest, allow: Bool) async -> Bool {
        do {
            try await Harness(transport: transport).answerApproval(request, allow: allow)
            pending.removeAll { $0.id == request.id }
            return true
        } catch {
            report(error)
            return false
        }
    }

    /// - Returns: 是否成功送达；失败时请求仍留在待处理集合里，可重试。
    @discardableResult
    func answer(_ request: QuestionRequest, answers: [String: QuestionAnswer]) async -> Bool {
        do {
            try await Harness(transport: transport).answerQuestion(request, answers: answers)
            questions.removeAll { $0.id == request.id }
            Diagnostics.shared.log(.info, "提问", "已作答 题数=\(answers.count)")
            return true
        } catch {
            Diagnostics.shared.log(.warn, "提问", "作答失败：\(DshBoard.message(error))")
            report(error)
            return false
        }
    }

    /// 列表载入的重试门槛。重建传输比单纯重试贵得多，所以只让持续失败跨过它。
    private enum ListLoadPolicy {
        /// 单次 load 最多尝试几次（首次 + 重试）。
        /// 留出重建后的余量：快速失败时第 6 次才凑满 60 秒，重建后还要能再试两次。
        static let maxAttempts = 8
        /// 至少连续失败几次才考虑重建。
        static let refreshAfterFailures = 3
        /// 且距第一次失败至少这么久，才认为不是一次瞬时抖动。
        static let refreshAfterSeconds: TimeInterval = 60
    }
}

/// 列表里的一节：一个工作区，或落单的会话。
struct DshGroup: Identifiable, Equatable {
    var id: String
    var title: String
    var sessions: [SessionSummary]
}

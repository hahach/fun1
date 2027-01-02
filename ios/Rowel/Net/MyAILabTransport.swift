import Foundation
import Network
import DshClientCore

/// 跟随流快照任务的句柄盒：TunnelStream.cancel 需要取消正在取快照的任务。
private final class MyAILabTaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
}

private struct MyAILabCachedConversation {
    var row: JSONValue
    var fetchedAt: Date
}

private struct MyAILabCachedHistory {
    var messages: [JSONValue]
    var toolCalls: [JSONValue]
    var fetchedAt: Date
}

/// 新建对话的本地占位：首条消息真正发出前不建服务端行，避免在列表里留下空白「新对话」。
private struct MyAILabPendingSession {
    var title: String? = nil
}

/// 一次发送的发送前基线：发送失败后据此确认服务端是否新增了这条 user 消息。
private struct MyAILabPromptBaseline {
    let sessionId: String
    let text: String
    let messageIds: Set<Int>
    let createdAt: Date
}

/// myAILab 第二后端：把 HTTP／SSE 接口仿真成 dsh 形状的 `RowelTransport`。
final class MyAILabTransport: RowelTransport, @unchecked Sendable {
    private let http: any MyAILabHTTP
    private let eventsBus: MyAILabEventBus
    let host: String

    private let lock = NSLock()
    private var runtimes: [String: MyAILabSessionRuntime] = [:]
    /// 界面显示用的当前选择（显式选择或 done.model 回填）。
    private var selections: [String: JSONValue] = [:]
    /// 用户显式选择的模型：只有它会在下一条 prompt 里作为 model／provider_id 发出。
    private var explicitSelections: [String: JSONValue] = [:]
    private var lastSelection: JSONValue?
    private var conversationCache: [String: MyAILabCachedConversation] = [:]
    private var historyCache: [String: MyAILabCachedHistory] = [:]
    private var pendingSessions: [String: MyAILabPendingSession] = [:]
    private var modelProviders: [String: String] = [:]
    private var silentStreams: [UUID: AsyncThrowingStream<JSONValue, Error>.Continuation] = [:]
    private var promptBaselines: [String: MyAILabPromptBaseline] = [:]
    private var stopped = false
    private var networkSatisfied = true
    private var pathMonitor: NWPathMonitor?
    private var monitorStarted = false

    private let refreshLock = NSLock()
    private var refreshTask: Task<Void, Error>?

    // MARK: - 生命周期与连接事实

    convenience init(baseURL: String, password: String?, profileStore: MyAILabProfileStore) {
        self.init(http: MyAILabHTTPClient(baseURL: baseURL, password: password, profileStore: profileStore))
    }

    /// 测试／注入入口。
    init(http: any MyAILabHTTP) {
        self.http = http
        self.host = http.host
        self.eventsBus = MyAILabEventBus()
    }

    var hostKey: String { host }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    var isNetworkSatisfied: Bool {
        lock.lock()
        defer { lock.unlock() }
        return networkSatisfied
    }

    var sshSession: DshSession? { nil }
    var degraded: Degraded? { nil }
    var connectionKind: ConnectionKind { .myAILab }
    var capabilities: TransportCapabilities { .myAILab }

    func connect() async throws {
        if isStopped { throw CancellationError() }
        try await establish(announce: true)
    }

    private func establish(announce: Bool) async throws {
        try Task.checkCancellation()
        let started = Date()
        do {
            try await http.connect()
        } catch {
            throw MyAILabHTTPClient.mapURLError(error)
        }
        try Task.checkCancellation()
        startNetworkMonitorIfNeeded()
        Diagnostics.shared.log(
            .info, "myAILab",
            "连接成功 \(host)，耗时 \(Int(Date().timeIntervalSince(started) * 1000))ms"
        )
        if announce { post(.dshTransportRecovered) }
    }

    func refresh(trigger: String) async throws {
        if isStopped { throw CancellationError() }
        refreshLock.lock()
        if let task = refreshTask {
            refreshLock.unlock()
            try await task.value
            return
        }
        let task = Task<Void, Error> { [weak self] in
            defer { self?.clearRefreshTask() }
            guard let self else { return }
            try await self.establish(announce: true)
        }
        refreshTask = task
        refreshLock.unlock()
        try await task.value
    }

    private func clearRefreshTask() {
        refreshLock.lock()
        refreshTask = nil
        refreshLock.unlock()
    }

    func close() async {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let monitor = pathMonitor
        pathMonitor = nil
        let allRuntimes = Array(runtimes.values)
        runtimes.removeAll()
        pendingSessions.removeAll()
        promptBaselines.removeAll()
        let silent = Array(silentStreams.values)
        silentStreams.removeAll()
        lock.unlock()

        monitor?.cancel()
        refreshLock.lock()
        let task = refreshTask
        refreshTask = nil
        refreshLock.unlock()
        task?.cancel()

        let error = CallError(code: "disconnected", message: "myAILab 连接已关闭")
        eventsBus.finishAll(error: error)
        for runtime in allRuntimes { runtime.finishAll(error: error) }
        for continuation in silent { continuation.finish() }
    }

    func runRemote(_ command: String) async throws -> String {
        throw CallError(code: "internal", message: "myAILab 不提供远程命令")
    }

    private func post(_ name: Notification.Name) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            DispatchQueue.main.async { NotificationCenter.default.post(name: name, object: nil) }
        }
    }

    // MARK: - 网络状态

    private func startNetworkMonitorIfNeeded() {
        lock.lock()
        if monitorStarted || stopped {
            lock.unlock()
            return
        }
        monitorStarted = true
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = path.status == .satisfied
            self.lock.lock()
            let was = self.networkSatisfied
            self.networkSatisfied = satisfied
            let stopped = self.stopped
            self.lock.unlock()
            guard was != satisfied, !stopped else { return }
            if !satisfied {
                Diagnostics.shared.log(.warn, "myAILab", "网络路径断开")
                self.post(.dshTransportNetworkLost)
                self.finishStreamsForNetworkLoss()
            } else {
                Diagnostics.shared.log(.info, "myAILab", "网络路径恢复")
                Task<Void, Never> { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self, !self.isStopped else { return }
                    do { try await self.refresh(trigger: "网络恢复") } catch { }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "myailab.netpath"))
    }

    private func finishStreamsForNetworkLoss() {
        let error = CallError(code: "disconnected", message: "网络已断开")
        lock.lock()
        let allRuntimes = Array(runtimes.values)
        let silent = Array(silentStreams.values)
        silentStreams.removeAll()
        lock.unlock()
        eventsBus.disconnectAll(error: error)
        for runtime in allRuntimes { runtime.finishAll(error: error) }
        for continuation in silent { continuation.finish() }
    }

    // MARK: - call 分派

    func call(_ endpoint: String, _ args: JSONValue) async throws -> JSONValue {
        if isStopped { throw CallError(code: "disconnected", message: "myAILab 连接已关闭") }
        let request = args["request"] ?? .emptyObject
        switch endpoint {
        case "session/list":
            // 带归档一并取：DshBoard 用 workspace/follow 的 archivedSessionIds 决定归档列表；
            // 默认列表（include_archived=0）会把归档会话藏掉，重启后归档页就空了。
            let value = try await http.json(
                "GET", "/api/conversations",
                query: [URLQueryItem(name: "include_archived", value: "1")],
                body: nil
            )
            updateConversationCache(value)
            return MyAILabSemantics.sessionList(value)

        case "session/create":
            // 新建对话只在本地占位：首条 session/prompt 带 new_conversation_id，由 /api/chat
            // 把会话行与首条 user 消息同事务创建；点 + 不产生任何服务端请求。
            let id = UUID().uuidString.lowercased()
            lock.lock()
            pendingSessions[id] = MyAILabPendingSession()
            lock.unlock()
            return .object(["sessionId": .string(id)])

        case "session/rename":
            guard let sessionId = request["sessionId"]?.stringValue,
                  let title = request["title"]?.stringValue else {
                throw invalidArguments(endpoint)
            }
            if isPending(sessionId) {
                // 还没有服务端行：先记在占位会话上，首次建会话时作为显式标题带上。
                setPendingTitle(sessionId, title)
                return .object(["ok": .bool(true)])
            }
            _ = try await http.json("PATCH", conversationPath(sessionId), query: [], body: .object(["title": .string(title)]))
            updateCachedTitle(sessionId, title)
            return .object(["ok": .bool(true)])

        case "workspace/archiveSession", "workspace/unarchiveSession":
            guard let sessionId = request["sessionId"]?.stringValue else {
                throw invalidArguments(endpoint)
            }
            if isPending(sessionId) {
                // 没有服务端行可归档：直接回成功，不为归档动作建会话。
                return .object(["ok": .bool(true)])
            }
            let archived = endpoint == "workspace/archiveSession"
            _ = try await http.json("PATCH", conversationPath(sessionId), query: [], body: .object(["archived": .bool(archived)]))
            return .object(["ok": .bool(true)])

        case "session/events":
            guard let sessionId = request["address"]?["sessionId"]?.stringValue else {
                throw invalidArguments(endpoint)
            }
            if isPending(sessionId) {
                return MyAILabSemantics.page(
                    messages: [],
                    toolCalls: [],
                    throughSeq: request["throughSeq"]?.intValue,
                    beforeSeq: request["beforeSeq"]?.intValue,
                    maxMessages: request["maxMessages"]?.intValue ?? 25
                )
            }
            let rows: [JSONValue]
            let tools: [JSONValue]
            if let cached = cachedHistory(sessionId) {
                rows = cached.messages
                tools = cached.toolCalls
            } else {
                async let messageRows = fetchMessages(sessionId)
                async let toolItems = fetchAllToolCalls(sessionId)
                rows = try await messageRows
                tools = try await toolItems
                storeHistory(sessionId, messages: rows, toolCalls: tools)
            }
            return MyAILabSemantics.page(
                messages: rows,
                toolCalls: tools,
                throughSeq: request["throughSeq"]?.intValue,
                beforeSeq: request["beforeSeq"]?.intValue,
                maxMessages: request["maxMessages"]?.intValue ?? 25
            )

        case "session/prompt":
            return try await prompt(request)

        case "session/cancel":
            guard let sessionId = request["sessionId"]?.stringValue else {
                throw invalidArguments(endpoint)
            }
            if isPending(sessionId) {
                return .object(["ok": .bool(true)])
            }
            let runtime = runtime(for: sessionId)
            let rows = try await fetchMessages(sessionId)
            runtime.ingestHistory(rows)
            var targets: [Int] = []
            var seen = Set<Int>()
            for row in rows {
                guard row["role"]?.stringValue == "assistant",
                      row["status"]?.stringValue == "generating",
                      let mid = row["id"]?.intValue else { continue }
                if seen.insert(mid).inserted { targets.append(mid) }
            }
            if targets.isEmpty, let latest = runtime.latestAssistantMid {
                targets = [latest]
            }
            for mid in targets {
                _ = try await http.json("POST", "/api/chat/\(mid)/stop", query: [], body: nil)
            }
            if !targets.isEmpty { invalidateHistory(sessionId) }
            return .object(["ok": .bool(true)])

        case "models/catalog":
            return try await modelsCatalog()

        case "session/projections":
            guard let sessionId = request["sessionId"]?.stringValue else {
                throw invalidArguments(endpoint)
            }
            let runtime = runtime(for: sessionId)
            // 会话行只在缓存缺失时取；列表/改名会更新缓存，避免每 ~10 秒拉一遍全量会话。
            let conversationRow: JSONValue?
            if isPending(sessionId) {
                // 未落库的占位会话不在任何列表里，别为它每 10 秒拉一遍全量会话。
                conversationRow = nil
            } else {
                conversationRow = await conversation(for: sessionId, maxAge: .greatestFiniteMagnitude)
            }
            return MyAILabSemantics.projections(
                asOfSeq: runtime.asOfSeq,
                title: conversationRow?["title"]?.stringValue ?? pendingTitle(sessionId),
                selection: selection(for: sessionId, conversation: conversationRow)
            )

        case "session/selectModel":
            guard let sessionId = request["sessionId"]?.stringValue,
                  let provider = request["provider"]?.stringValue,
                  let model = request["model"]?.stringValue else {
                throw invalidArguments(endpoint)
            }
            let selection: JSONValue = .object(["provider": .string(provider), "model": .string(model)])
            lock.lock()
            selections[sessionId] = selection
            explicitSelections[sessionId] = selection
            lastSelection = selection
            lock.unlock()
            return .object(["ok": .bool(true)])

        case "session/attachment":
            guard let attachment = request["attachment"],
                  let id = attachment["attachmentId"]?.stringValue else {
                throw invalidArguments(endpoint)
            }
            let requestedType = attachment["mediaType"]?.stringValue
            let (data, contentType) = try await http.raw("/api/chat/attachments/\(MyAILabHTTPClient.encodePathSegment(id))/raw")
            return .object([
                "attachment": .object(["mediaType": .string(contentType ?? requestedType ?? "application/octet-stream")]),
                "data": .string(data.base64EncodedString())
            ])

        case "$events/result":
            return try await answerEvent(args)

        default:
            throw unsupported(endpoint)
        }
    }

    private func conversationPath(_ sessionId: String) -> String {
        "/api/conversations/\(MyAILabHTTPClient.encodePathSegment(sessionId))"
    }

    private func invalidArguments(_ endpoint: String) -> CallError {
        CallError(code: "invalid", message: "myAILab 调用参数不完整：\(endpoint)")
    }

    private func unsupported(_ endpoint: String) -> CallError {
        switch endpoint {
        case "directoryPicker/list":
            return CallError(code: "directory-picker/unavailable", message: "myAILab 不提供目录浏览")
        case "session/searchStream":
            return CallError(code: "internal", message: "myAILab 不提供会话全文搜索")
        default:
            return CallError(code: "internal", message: "myAILab 不提供 \(endpoint)")
        }
    }

    // MARK: - 模型目录与选择

    private func modelsCatalog() async throws -> JSONValue {
        let providersValue = try await http.json("GET", "/api/providers", query: [], body: nil)
        let providers = providersValue.arrayValue ?? []
        var modelsByProvider: [String: JSONValue] = [:]
        var mapping: [String: String] = [:]
        var failures: [JSONValue] = []
        for provider in providers where MyAILabSemantics.isLLMProvider(provider) {
            if Task.isCancelled { throw CancellationError() }
            guard let pid = provider["id"]?.stringValue else { continue }
            let name = provider["name"]?.stringValue ?? pid
            let path = "/api/providers/\(MyAILabHTTPClient.encodePathSegment(pid))/models"
            do {
                let value = try await http.json("GET", path, query: [], body: nil)
                modelsByProvider[pid] = value
                for model in value["models"]?.arrayValue ?? [] {
                    if let id = model["id"]?.stringValue { mapping[id] = pid }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                modelsByProvider[pid] = .object(["models": .array([])])
                failures.append(.object([
                    "id": .string(pid),
                    "name": .string(name),
                    "message": .string(Self.message(error))
                ]))
            }
        }
        if !failures.isEmpty {
            Diagnostics.shared.log(.warn, "myAILab", "模型目录有 \(failures.count) 个供应商加载失败")
        }
        lock.lock()
        modelProviders = mapping
        let fallback = lastSelection
        lock.unlock()
        if Task.isCancelled { throw CancellationError() }
        return MyAILabSemantics.catalog(
            providers: providers,
            modelsByProvider: modelsByProvider,
            defaultSelection: resolveSelection(fallback, mapping: mapping),
            failures: failures
        )
    }

    private func resolveSelection(_ selection: JSONValue?, mapping: [String: String]) -> JSONValue? {
        guard let selection,
              let model = selection["model"]?.stringValue,
              !model.isEmpty else { return nil }
        let provider = selection["provider"]?.stringValue ?? ""
        let resolved = provider.isEmpty ? (mapping[model] ?? "") : provider
        return .object(["provider": .string(resolved), "model": .string(model)])
    }

    private func selection(for sessionId: String, conversation: JSONValue?) -> JSONValue? {
        lock.lock()
        let local = selections[sessionId]
        let mapping = modelProviders
        lock.unlock()
        if let local, let resolved = resolveSelection(local, mapping: mapping) {
            return resolved
        }
        guard let conversation,
              let model = conversation["model"]?.stringValue,
              !model.isEmpty else { return nil }
        let provider = conversation["model_provider_id"]?.stringValue ?? ""
        return resolveSelection(
            .object(["provider": .string(provider), "model": .string(model)]),
            mapping: mapping
        )
    }

    // MARK: - 会话历史与快照

    private func fetchMessages(_ sessionId: String) async throws -> [JSONValue] {
        let path = "\(conversationPath(sessionId))/messages"
        let value = try await http.json("GET", path, query: [], body: nil)
        return value.arrayValue ?? []
    }

    /// 服务端已受理后尽早记录 user 行 → requestId 的对应；失败不影响发送。
    private func recordPromptUserRpc(
        sessionId: String,
        requestId: String,
        text: String,
        runtime: MyAILabSessionRuntime
    ) async {
        guard let rows = try? await fetchMessages(sessionId) else { return }
        runtime.ingestHistory(rows)
        guard let lastUser = rows.lastIndex(where: { row in
            guard row["role"]?.stringValue == "user" else { return false }
            if text.isEmpty { return true }
            return row["content"]?.stringValue == text
        }), let userId = rows[lastUser]["id"]?.intValue else { return }
        _ = runtime.rememberRpcOverrides([userId: requestId])
    }

    private func fetchAllToolCalls(_ sessionId: String) async throws -> [JSONValue] {
        var all: [JSONValue] = []
        var beforeSeq: Int? = nil
        let path = "\(conversationPath(sessionId))/tool-calls"
        for _ in 0..<100 {
            var query = [URLQueryItem(name: "limit", value: "200")]
            if let beforeSeq { query.append(URLQueryItem(name: "before_seq", value: String(beforeSeq))) }
            let value = try await http.json("GET", path, query: query, body: nil)
            all.append(contentsOf: value["items"]?.arrayValue ?? [])
            guard value["has_more"]?.boolValue == true,
                  let next = value["next_before_seq"]?.intValue else { break }
            beforeSeq = next
        }
        all.sort { lhs, rhs in
            let left = lhs["seq"]?.intValue ?? 0
            let right = rhs["seq"]?.intValue ?? 0
            return left < right
        }
        return all
    }

    /// 归档会话 id：workspace/follow 的 baseline 用（myAILab 没有工作区分组，只有归档位）。
    /// 失败或取消必须原样抛出：把失败吞成空数组会让 baseline 把已归档会话放回主列表。
    private func archivedSessionIds() async throws -> [String] {
        let value = try await http.json(
            "GET", "/api/conversations",
            query: [URLQueryItem(name: "include_archived", value: "1")],
            body: nil
        )
        return (value.arrayValue ?? []).compactMap { row in
            let archived = row["archived"]?.intValue == 1 || row["archived"]?.boolValue == true
            guard archived else { return nil }
            return row["id"]?.stringValue
        }
    }

    private func updateConversationCache(_ value: JSONValue) {
        let rows = value.arrayValue ?? value["items"]?.arrayValue ?? []
        let now = Date()
        lock.lock()
        for row in rows {
            guard let id = row["id"]?.stringValue else { continue }
            conversationCache[id] = MyAILabCachedConversation(row: row, fetchedAt: now)
        }
        lock.unlock()
    }

    private func updateCachedTitle(_ sessionId: String, _ title: String) {
        lock.lock()
        if let entry = conversationCache[sessionId] {
            var fields = entry.row.objectValue ?? [:]
            fields["title"] = .string(title)
            conversationCache[sessionId] = MyAILabCachedConversation(row: .object(fields), fetchedAt: Date())
        }
        lock.unlock()
    }

    private func cachedConversation(_ sessionId: String, maxAge: TimeInterval) -> JSONValue? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = conversationCache[sessionId] else { return nil }
        if maxAge.isFinite, Date().timeIntervalSince(entry.fetchedAt) > maxAge { return nil }
        return entry.row
    }

    private func storeHistory(_ sessionId: String, messages: [JSONValue], toolCalls: [JSONValue]) {
        lock.lock()
        historyCache[sessionId] = MyAILabCachedHistory(
            messages: messages,
            toolCalls: toolCalls,
            fetchedAt: Date()
        )
        lock.unlock()
    }

    private func cachedHistory(_ sessionId: String) -> (messages: [JSONValue], toolCalls: [JSONValue])? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = historyCache[sessionId] else { return nil }
        return (entry.messages, entry.toolCalls)
    }

    private func invalidateHistory(_ sessionId: String) {
        lock.lock()
        historyCache.removeValue(forKey: sessionId)
        lock.unlock()
    }

    private func conversation(for sessionId: String, maxAge: TimeInterval = 10) async -> JSONValue? {
        if let cached = cachedConversation(sessionId, maxAge: maxAge) { return cached }
        if let list = try? await http.json(
            "GET",
            "/api/conversations",
            query: [URLQueryItem(name: "include_archived", value: "1")],
            body: nil
        ) {
            updateConversationCache(list)
        }
        return cachedConversation(sessionId, maxAge: .greatestFiniteMagnitude)
    }

    // MARK: - 会话运行时

    private func runtime(for sessionId: String) -> MyAILabSessionRuntime {
        lock.lock()
        if let existing = runtimes[sessionId] {
            lock.unlock()
            return existing
        }
        let runtime = MyAILabSessionRuntime(sessionId: sessionId)
        runtimes[sessionId] = runtime
        lock.unlock()
        return runtime
    }

    // MARK: - 本地占位会话

    private func isPending(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingSessions[sessionId] != nil
    }

    private func pendingTitle(_ sessionId: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return pendingSessions[sessionId]?.title
    }

    private func setPendingTitle(_ sessionId: String, _ title: String) {
        lock.lock()
        if var entry = pendingSessions[sessionId] {
            entry.title = title
            pendingSessions[sessionId] = entry
        }
        lock.unlock()
    }

    /// 新会话的首条 chat 已被服务端受理：去掉本地占位；占位期间若改过名，
    /// 再显式 PATCH 一次标题（服务端会把 title_edited 置 1，不再自动覆盖）。
    private func materializePending(_ sessionId: String) async {
        lock.lock()
        let title = pendingSessions.removeValue(forKey: sessionId)?.title
        lock.unlock()
        guard let title, !title.isEmpty else { return }
        do {
            _ = try await http.json(
                "PATCH", conversationPath(sessionId), query: [], body: .object(["title": .string(title)])
            )
            updateCachedTitle(sessionId, title)
        } catch {
            Diagnostics.shared.log(.warn, "myAILab", "新会话标题写入失败 \(sessionId)：\(Self.message(error))")
        }
    }

    /// 首条 chat 请求失败后核对服务端状态：
    /// - 404：会话未创建，保留占位，重试仍带 new_conversation_id；
    /// - 有消息：服务端已受理（例如响应丢失），去掉占位，后续按真实会话继续；
    /// - 200 空会话：尽力删除并保留占位。
    private func settlePendingAfterChatFailure(_ sessionId: String) async {
        guard isPending(sessionId) else { return }
        do {
            let rows = try await fetchMessages(sessionId)
            if rows.isEmpty {
                do {
                    _ = try await http.json("DELETE", conversationPath(sessionId), query: [], body: nil)
                } catch let rpc as CallError where rpc.code == "not-found" {
                    // 已经被删掉：保持占位即可。
                } catch {
                    Diagnostics.shared.log(.warn, "myAILab", "清理空会话失败 \(sessionId)：\(Self.message(error))")
                }
                lock.lock()
                conversationCache.removeValue(forKey: sessionId)
                historyCache.removeValue(forKey: sessionId)
                lock.unlock()
                return
            }
            await materializePending(sessionId)
        } catch let rpc as CallError where rpc.code == "not-found" {
            return
        } catch {
            return
        }
    }

    // MARK: - open 分派

    func open(_ endpoint: String, _ args: JSONValue) async -> TunnelStream {
        if isStopped {
            return errorStream(CallError(code: "disconnected", message: "myAILab 连接已关闭"))
        }
        switch endpoint {
        case "session/follow":
            let request = args["request"] ?? .emptyObject
            guard let sessionId = request["address"]?["sessionId"]?.stringValue else {
                return errorStream(invalidArguments(endpoint))
            }
            return openFollow(sessionId: sessionId, maxMessages: request["maxMessages"]?.intValue ?? 25)

        case "workspace/follow":
            if Task.isCancelled { return errorStream(CancellationError()) }
            do {
                let archived = try await archivedSessionIds()
                try Task.checkCancellation()
                let baseline: JSONValue = .object([
                    "type": .string("baseline"),
                    "value": .object([
                        "items": .array([]),
                        "archivedSessionIds": .array(archived.map(JSONValue.string)),
                        "pinnedSessionIds": .array([])
                    ])
                ])
                return silentStream(initial: baseline)
            } catch {
                // 取不到归档集就不发 baseline：宁可这轮工作区流失败等下次重开，
                // 也不能拿空归档集把已归档会话放进主列表。
                return errorStream(error)
            }

        case "session/control":
            let baseline: JSONValue = .object([
                "type": .string("baseline"),
                "value": .object([
                    "projections": .object(["asOfSeq": .number(0), "values": .emptyObject])
                ])
            ])
            return silentStream(initial: baseline)

        case "$events":
            let (subscriber, stream) = eventsBus.subscribe(ready: MyAILabSemantics.ready(clientId: eventsBus.clientId))
            return TunnelStream(sid: subscriber.sid, items: stream, cancel: { subscriber.finish() })

        default:
            return errorStream(unsupported(endpoint))
        }
    }

    private func errorStream(_ error: Error) -> TunnelStream {
        let sid = UUID().uuidString
        let items = AsyncThrowingStream<JSONValue, Error> { continuation in
            continuation.finish(throwing: error)
        }
        return TunnelStream(sid: sid, items: items, cancel: {})
    }

    private func silentStream(initial: JSONValue) -> TunnelStream {
        var continuation: AsyncThrowingStream<JSONValue, Error>.Continuation!
        let items = AsyncThrowingStream<JSONValue, Error>(bufferingPolicy: .unbounded) { continuation = $0 }
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.removeSilentStream(id)
        }
        continuation.yield(initial)
        lock.lock()
        if stopped {
            lock.unlock()
            continuation.finish()
            return TunnelStream(sid: id.uuidString, items: items, cancel: {})
        }
        silentStreams[id] = continuation
        lock.unlock()
        return TunnelStream(sid: id.uuidString, items: items, cancel: { [weak self] in
            self?.finishSilentStream(id)
        })
    }

    private func finishSilentStream(_ id: UUID) {
        lock.lock()
        let continuation = silentStreams.removeValue(forKey: id)
        lock.unlock()
        continuation?.finish()
    }

    private func removeSilentStream(_ id: UUID) {
        lock.lock()
        silentStreams.removeValue(forKey: id)
        lock.unlock()
    }

    private func openFollow(sessionId: String, maxMessages: Int) -> TunnelStream {
        let runtime = runtime(for: sessionId)
        let subscription = runtime.subscribe()
        let box = MyAILabTaskBox()
        let cancel: @Sendable () -> Void = {
            box.task?.cancel()
            subscription.subscriber.finish()
        }
        let tunnel = TunnelStream(sid: subscription.subscriber.sid, items: subscription.stream, cancel: cancel)
        box.task = Task<Void, Never> { [weak self] in
            guard let self else {
                runtime.fail(subscriber: subscription.subscriber, error: CallError(code: "disconnected", message: "myAILab 连接已关闭"))
                return
            }
            do {
                // 本地占位会话（首条消息尚未发出）：直接给空快照，不请求服务端。
                if self.isPending(sessionId) {
                    let options = MyAILabSnapshotOptions(
                        maxMessages: maxMessages,
                        title: self.pendingTitle(sessionId),
                        selection: self.selection(for: sessionId, conversation: nil),
                        overrides: subscription.overrides,
                        attemptNumbers: runtime.attemptNumbers(),
                        minAsOfSeq: runtime.asOfSeq,
                        rpcOverrides: runtime.rpcOverridesSnapshot()
                    )
                    let meta = MyAILabSemantics.snapshot(messages: [], toolCalls: [], options: options)
                    runtime.applySnapshotMetadata(meta)
                    runtime.attach(subscriber: subscription.subscriber, snapshot: meta.snapshot, meta: meta)
                    return
                }
                async let messageRows = self.fetchMessages(sessionId)
                async let toolItems = self.fetchAllToolCalls(sessionId)
                let rows = try await messageRows
                let tools = try await toolItems
                let conversation = await self.conversation(for: sessionId)
                self.storeHistory(sessionId, messages: rows, toolCalls: tools)
                let options = MyAILabSnapshotOptions(
                    maxMessages: maxMessages,
                    title: conversation?["title"]?.stringValue,
                    selection: self.selection(for: sessionId, conversation: conversation),
                    overrides: subscription.overrides,
                    attemptNumbers: runtime.attemptNumbers(),
                    minAsOfSeq: runtime.asOfSeq,
                    rpcOverrides: runtime.rpcOverridesSnapshot()
                )
                let meta = MyAILabSemantics.snapshot(messages: rows, toolCalls: tools, options: options)
                runtime.applySnapshotMetadata(meta)
                runtime.attach(subscriber: subscription.subscriber, snapshot: meta.snapshot, meta: meta)
                if !Task.isCancelled, let generating = meta.generating, !meta.usedLiveOverride,
                   !runtime.hasStreamTask(mid: generating.mid) {
                    self.ensureResumeTask(sessionId: sessionId, runtime: runtime, generating: generating)
                }
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                Diagnostics.shared.log(.warn, "myAILab", "跟随流快照失败：\(Self.message(error))")
                runtime.fail(subscriber: subscription.subscriber, error: error)
            }
        }
        return tunnel
    }

    // MARK: - 续流

    private func ensureResumeTask(sessionId: String, runtime: MyAILabSessionRuntime, generating: MyAILabGenerating,
                                  announceStart: Bool = false) {
        guard !isStopped else { return }
        let token = UUID()
        guard runtime.reserveTaskIfAbsent(token: token, mid: generating.mid) else { return }
        runtime.beginLiveState(
            mid: generating.mid,
            token: token,
            turn: generating.turn,
            step: generating.step,
            attemptId: generating.attemptId,
            startedAfterSeq: generating.startedAfterSeq,
            text: generating.text,
            reasoning: generating.reasoning
        )
        let task = Task<Void, Never> { [weak self] in
            guard let self else {
                runtime.unregisterTask(token: token)
                runtime.endLiveState(mid: generating.mid, token: token)
                return
            }
            var nextFallback: MyAILabGenerating? = nil
            var nextTerminal: (state: String, message: String?)? = nil
            defer {
                runtime.unregisterTask(token: token)
                runtime.endLiveState(mid: generating.mid, token: token)
                if let fallback = nextFallback, !Task.isCancelled {
                    self.resumeAfterInterruption(
                        sessionId: sessionId,
                        runtime: runtime,
                        fallback: fallback,
                        terminal: nextTerminal
                    )
                }
            }
            let frames: AsyncThrowingStream<SSEFrame, Error>
            do {
                frames = try await self.http.sse("GET", "/api/chat/stream/\(generating.mid)", body: nil)
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                Diagnostics.shared.log(.warn, "myAILab", "续流请求失败 mid=\(generating.mid)：\(Self.message(error))")
                self.publishResumeFailure(runtime: runtime, turn: generating.turn, message: Self.message(error))
                return
            }
            let emitter = MyAILabTurnEmitter(
                mid: generating.mid,
                sessionId: sessionId,
                turn: generating.turn,
                step: generating.step,
                attemptId: generating.attemptId,
                startedAfterSeq: generating.startedAfterSeq,
                seq: runtime.seq,
                announceStart: announceStart,
                initialText: generating.text,
                initialReasoning: generating.reasoning
            )
            var iterator = frames.makeAsyncIterator()
            do {
                while let frame = try await iterator.next() {
                    let output = emitter.consume(frame: frame)
                    self.publish(output: output, emitter: emitter, mid: generating.mid, runtime: runtime, token: token)
                    if output.done { return }
                }
                if !Task.isCancelled {
                    if emitter.hasTerminalSignal {
                        let reason = emitter.lastError ?? "连接已中断"
                        Diagnostics.shared.log(.warn, "myAILab", "续流收到终态但未见 done，重取快照核对 mid=\(emitter.mid) state=\(emitter.terminalOutcome?.state ?? "未知")：\(reason)")
                        nextFallback = self.resumeState(from: emitter)
                        nextTerminal = emitter.terminalOutcome
                    } else {
                        let output = emitter.finishWithoutDone(message: emitter.lastError ?? "连接已中断")
                        self.publish(output: output, emitter: emitter, mid: generating.mid, runtime: runtime, token: token)
                    }
                }
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                if emitter.hasTerminalSignal {
                    let reason = emitter.lastError ?? Self.message(error)
                    Diagnostics.shared.log(.warn, "myAILab", "续流收到终态但未见 done，重取快照核对 mid=\(emitter.mid) state=\(emitter.terminalOutcome?.state ?? "未知")：\(reason)")
                    nextFallback = self.resumeState(from: emitter)
                    nextTerminal = emitter.terminalOutcome
                } else {
                    let output = emitter.finishWithoutDone(message: emitter.lastError ?? Self.message(error))
                    self.publish(output: output, emitter: emitter, mid: generating.mid, runtime: runtime, token: token)
                }
            }
        }
        runtime.attachTask(token: token, task: task)
    }

    private func publishResumeFailure(runtime: MyAILabSessionRuntime, turn: Int, message: String) {
        let event = MyAILabSemantics.eventItem(
            type: "turn/end",
            seq: runtime.seq.next(),
            time: Self.nowMillis(),
            data: .object([
                "turn": .number(Double(turn)),
                "reason": .object([
                    "kind": .string("failed"),
                    "error": .object(["message": .string(message)])
                ])
            ])
        )
        runtime.publishStandalone([event])
    }

    // MARK: - 发送

    private func prompt(_ request: JSONValue) async throws -> JSONValue {
        guard let sessionId = request["sessionId"]?.stringValue,
              let requestId = request["requestId"]?.stringValue else {
            throw invalidArguments("session/prompt")
        }
        let runtime = runtime(for: sessionId)
        // 没有历史就无法确定轮号；宁可先不发送，也不要用错轮号发实时事件。
        guard await ensureHistoryLoaded(sessionId: sessionId, runtime: runtime) else {
            if Task.isCancelled { throw CancellationError() }
            throw CallError(code: "internal", message: "无法读取会话历史，消息未发送")
        }
        let content = request["content"]?.arrayValue ?? []
        var textParts: [String] = []
        var imageRefs: [MyAILabImageRef] = []
        var attachmentIds: [String] = []
        for block in content {
            switch block["type"]?.stringValue {
            case "text":
                if let text = block["text"]?.stringValue { textParts.append(text) }
            case "image":
                guard let mediaType = block["mediaType"]?.stringValue,
                      let base64 = block["data"]?.stringValue,
                      let data = Data(base64Encoded: base64) else {
                    throw CallError(code: "invalid", message: "myAILab 图片附件格式无效")
                }
                let name = block["name"]?.stringValue
                let uploaded = try await http.upload(filename: name ?? "image", mime: mediaType, data: data)
                guard let id = uploaded["id"]?.stringValue else {
                    throw CallError(code: "internal", message: "myAILab 附件上传未返回 id")
                }
                attachmentIds.append(id)
                imageRefs.append(MyAILabImageRef(
                    id: id,
                    mediaType: uploaded["mime"]?.stringValue ?? mediaType,
                    bytes: uploaded["byte_size"]?.intValue,
                    width: uploaded["width"]?.intValue,
                    height: uploaded["height"]?.intValue,
                    name: uploaded["filename"]?.stringValue ?? name
                ))
            default:
                break
            }
        }
        let text = textParts.joined()
        // 本地占位的新会话：首条 chat 用 new_conversation_id 让服务端把会话行与首条
        // user 消息同事务创建；之后的轮次才带 conversation_id。
        let pending = isPending(sessionId)
        var body: [String: JSONValue] = [
            "message": .string(text),
            "attachments": .array(attachmentIds.map(JSONValue.string)),
            "client_op_id": .string(requestId)
        ]
        if pending {
            body["new_conversation_id"] = .string(sessionId)
        } else {
            body["conversation_id"] = .string(sessionId)
        }
        lock.lock()
        let selection = explicitSelections[sessionId]
        lock.unlock()
        if let selection {
            if let provider = selection["provider"]?.stringValue { body["provider_id"] = .string(provider) }
            if let model = selection["model"]?.stringValue { body["model"] = .string(model) }
        }

        recordPromptBaseline(sessionId: sessionId, requestId: requestId, text: text, runtime: runtime)
        let frames: AsyncThrowingStream<SSEFrame, Error>
        do {
            frames = try await http.sse("POST", "/api/chat", body: .object(body))
        } catch let duplicate as MyAILabDuplicateError {
            if pending { await materializePending(sessionId) }
            try await handleDuplicate(
                sessionId: sessionId,
                requestId: requestId,
                text: text,
                images: imageRefs,
                duplicate: duplicate
            )
            return .object(["ok": .bool(true)])
        } catch {
            if pending { await settlePendingAfterChatFailure(sessionId) }
            throw error
        }

        if pending { await materializePending(sessionId) }
        // 新轮次开始后缓存的历史会落后；下次翻页/快照刷新重新取。
        invalidateHistory(sessionId)
        let token = UUID()
        runtime.reserveTask(token: token, mid: nil)
        let task = Task<Void, Never> { [weak self] in
            guard let self else {
                runtime.unregisterTask(token: token)
                return
            }
            await self.runPromptStream(
                sessionId: sessionId,
                requestId: requestId,
                text: text,
                images: imageRefs,
                frames: frames,
                runtime: runtime,
                token: token
            )
        }
        runtime.attachTask(token: token, task: task)
        // 服务端已受理（user 行已落库）：在 prompt 返回前记下 user 行 → requestId，
        // 后续快照才能带上 rpcId，把 Conversation 的乐观气泡撤掉。
        await recordPromptUserRpc(
            sessionId: sessionId,
            requestId: requestId,
            text: text,
            runtime: runtime
        )
        // 服务端已受理（SSE 响应已建立）即视为发送成功，不等首个 status、更不等整轮。
        // 后台流任务独立于调用方生命周期：调用方超时取消也不取消它。
        return .object(["ok": .bool(true)])
    }

    /// 记下发送前的消息基线；仅保留最近若干条，避免长期积累。
    private func recordPromptBaseline(
        sessionId: String,
        requestId: String,
        text: String,
        runtime: MyAILabSessionRuntime
    ) {
        let baseline = MyAILabPromptBaseline(
            sessionId: sessionId,
            text: text,
            messageIds: runtime.knownMessageIdsSnapshot(),
            createdAt: Date()
        )
        lock.lock()
        promptBaselines[requestId] = baseline
        if promptBaselines.count > 32,
           let oldest = promptBaselines.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
            promptBaselines.removeValue(forKey: oldest)
        }
        lock.unlock()
    }

    /// 发送失败/超时后核对服务端是否已持久化这条 user 消息。
    /// 先认 runtime 已建立的 rpcOverride，再认发送前基线之后新增的 user 行；
    /// 基线里已有的同文消息、已被其它 requestId 认领的行都不算。
    func promptAccepted(sessionId: String, requestId: String, text: String) async -> Bool {
        guard let rows = try? await fetchMessages(sessionId) else { return false }
        let runtime = runtime(for: sessionId)
        runtime.ingestHistory(rows)
        let overrides = runtime.rpcOverridesSnapshot()
        lock.lock()
        let baseline = promptBaselines[requestId]
        lock.unlock()
        if let baseline, baseline.sessionId != sessionId { return false }
        for row in rows where row["role"]?.stringValue == "user" {
            guard let id = row["id"]?.intValue else { continue }
            if overrides[id] == requestId {
                // 发送前就存在的同文行即便被误挂到本次 requestId 也不算新受理。
                if let baseline, baseline.messageIds.contains(id) { continue }
                return true
            }
        }
        guard let baseline else { return false }
        let wanted = (text.isEmpty ? baseline.text : text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for row in rows where row["role"]?.stringValue == "user" {
            guard let id = row["id"]?.intValue, !baseline.messageIds.contains(id) else { continue }
            if let claimed = overrides[id], claimed != requestId { continue }
            let stored = (row["content"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if wanted.isEmpty || stored == wanted {
                // 后续快照带上 source.rpcId，界面才能撤掉乐观气泡。
                _ = runtime.rememberRpcOverrides([id: requestId])
                return true
            }
        }
        return false
    }

    private func runPromptStream(
        sessionId: String,
        requestId: String,
        text: String,
        images: [MyAILabImageRef],
        frames: AsyncThrowingStream<SSEFrame, Error>,
        runtime: MyAILabSessionRuntime,
        token: UUID
    ) async {
        var iterator = frames.makeAsyncIterator()
        var startedMid: Int? = nil
        var emitter: MyAILabTurnEmitter? = nil
        var resumeFallback: MyAILabGenerating? = nil
        var resumeTerminal: (state: String, message: String?)? = nil
        // 首个带 message_id 的 status 之前收到的帧。正常服务端首帧就带 mid；
        // 首帧缺失时先攒着，等后续 status／done 带出 mid 再整段补喂。
        var bufferedFrames: [SSEFrame] = []
        var bufferedTerminal: (state: String, message: String?)? = nil
        var bufferedError: String? = nil
        // 首帧缺失时按快照定位 mid：后续非心跳帧驱动，带节流重试，成功即停。
        var lastSnapshotAttempt: Date? = nil
        let snapshotRetryInterval: TimeInterval = 0.5
        defer {
            runtime.unregisterTask(token: token)
            if let mid = startedMid { runtime.endLiveState(mid: mid, token: token) }
            // 意外中断：等当前任务从运行时摘掉后，再重取快照并续流。
            if let fallback = resumeFallback, !Task.isCancelled {
                resumeAfterInterruption(
                    sessionId: sessionId,
                    runtime: runtime,
                    fallback: fallback,
                    terminal: resumeTerminal
                )
            }
        }
        do {
            while let frame = try await iterator.next() {
                if Task.isCancelled { return }
                let data = Self.frameData(frame)
                let type = data?["type"]?.stringValue ?? frame.event ?? ""
                if startedMid == nil {
                    // 首事件用 message_id 判别；text 是人读文案，状态心跳没有 message_id（D1 §3.3）。
                    // 首帧缺失时不能把后续帧丢掉：先缓冲，等后续 status／done 带出 mid 再整段补喂。
                    // 若已出现正文/工具等非心跳帧而 mid 仍未知，先按服务端快照定位本轮
                    // assistant 占位行；失败后由后续非心跳帧节流重试，避免整轮都憋到 done。
                    var resolvedMid: Int? = nil
                    var resolvedSource: String? = nil
                    if type == "status", let mid = data?["message_id"]?.intValue {
                        resolvedMid = mid
                        resolvedSource = "status"
                    } else if type == "done", let mid = data?["message_id"]?.intValue {
                        resolvedMid = mid
                        resolvedSource = "done"
                    } else {
                        let isHeartbeat = type == "status"
                            && (data?["state"]?.stringValue ?? "").isEmpty
                        let now = Date()
                        let mayAttempt = lastSnapshotAttempt.map {
                            now.timeIntervalSince($0) >= snapshotRetryInterval
                        } ?? true
                        if mayAttempt, !isHeartbeat {
                            let recovered = await resolvePromptMidFromSnapshot(
                                sessionId: sessionId,
                                requestId: requestId,
                                text: text,
                                runtime: runtime
                            )
                            // 从这次尝试结束起算节流窗口：快照本身慢时也不会逐帧连打。
                            lastSnapshotAttempt = Date()
                            if let recovered {
                                resolvedMid = recovered.mid
                                resolvedSource = "snapshot"
                            }
                        }
                    }
                    if let mid = resolvedMid {
                        startedMid = mid
                        guard let newEmitter = await beginPromptTurn(
                            mid: mid,
                            sessionId: sessionId,
                            requestId: requestId,
                            text: text,
                            images: images,
                            runtime: runtime,
                            token: token
                        ) else {
                            if Task.isCancelled { return }
                            Diagnostics.shared.log(.warn, "myAILab", "回复流无法读取会话历史，无法确定轮号 mid=\(mid)")
                            return
                        }
                        emitter = newEmitter
                        bufferedFrames.append(frame)
                        logBufferedPromptStart(bufferedFrames, source: resolvedSource ?? "unknown", mid: mid)
                        for buffered in bufferedFrames {
                            let output = newEmitter.consume(frame: buffered)
                            publish(output: output, emitter: newEmitter, mid: mid, runtime: runtime, token: token)
                            if output.done { return }
                        }
                        bufferedFrames.removeAll()
                        if resolvedSource == "done" { return }
                        continue
                    }
                    if type == "status", let state = data?["state"]?.stringValue, !state.isEmpty {
                        bufferedTerminal = (state, data?["text"]?.stringValue)
                    } else if type == "error" {
                        if let message = data?["message"]?.stringValue, !message.isEmpty {
                            bufferedError = message
                        }
                        if bufferedTerminal == nil {
                            bufferedTerminal = ("failed", bufferedError)
                        }
                    }
                    bufferedFrames.append(frame)
                    continue
                }
                if let current = emitter {
                    let output = current.consume(frame: frame)
                    publish(output: output, emitter: current, mid: startedMid!, runtime: runtime, token: token)
                    if output.done { return }
                }
            }
            if let current = emitter, !current.done, !Task.isCancelled {
                let reason = current.lastError ?? "连接已中断"
                if current.hasTerminalSignal {
                    Diagnostics.shared.log(.warn, "myAILab", "回复流收到终态但未见 done，重取快照核对 mid=\(current.mid) state=\(current.terminalOutcome?.state ?? "未知")：\(reason)")
                    resumeFallback = resumeState(from: current)
                    resumeTerminal = current.terminalOutcome
                } else {
                    Diagnostics.shared.log(.warn, "myAILab", "回复流中断，按 mid 重取快照后续流 mid=\(current.mid)：\(reason)")
                    resumeFallback = resumeState(from: current)
                }
                return
            } else if startedMid == nil, !Task.isCancelled {
                Diagnostics.shared.log(.warn, "myAILab", "回复流在首个 message_id 前结束：缓冲 \(bufferedFrames.count) 帧，尝试按快照定位 mid")
                if let recovered = await resolvePromptMidFromSnapshot(sessionId: sessionId, requestId: requestId, text: text, runtime: runtime) {
                    startedMid = recovered.mid
                    resumeFallback = recovered.fallback
                    resumeTerminal = bufferedTerminal
                    Diagnostics.shared.log(.warn, "myAILab", "回复流按快照定位 mid=\(recovered.mid)，交给快照核对/续流")
                    return
                }
                Diagnostics.shared.log(.warn, "myAILab", "回复流在首个 message_id 前结束且未能定位 mid：\(bufferedError ?? "myAILab 流在开始前结束")")
            }
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            if startedMid == nil {
                Diagnostics.shared.log(.warn, "myAILab", "回复流在首个 message_id 前断开：\(Self.message(error))，缓冲 \(bufferedFrames.count) 帧，尝试按快照定位 mid")
                if let recovered = await resolvePromptMidFromSnapshot(sessionId: sessionId, requestId: requestId, text: text, runtime: runtime) {
                    startedMid = recovered.mid
                    resumeFallback = recovered.fallback
                    resumeTerminal = bufferedTerminal
                    Diagnostics.shared.log(.warn, "myAILab", "回复流按快照定位 mid=\(recovered.mid)，交给快照核对/续流")
                    return
                }
                Diagnostics.shared.log(.warn, "myAILab", "回复流在首个 message_id 前断开且未能定位 mid：\(bufferedError ?? Self.message(error))")
                return
            }
            if let current = emitter, !current.done {
                let reason = current.lastError ?? Self.message(error)
                if current.hasTerminalSignal {
                    Diagnostics.shared.log(.warn, "myAILab", "回复流收到终态但未见 done，重取快照核对 mid=\(current.mid) state=\(current.terminalOutcome?.state ?? "未知")：\(reason)")
                    resumeFallback = resumeState(from: current)
                    resumeTerminal = current.terminalOutcome
                } else {
                    Diagnostics.shared.log(.warn, "myAILab", "回复流断开，按 mid 重取快照后续流 mid=\(current.mid)：\(reason)")
                    resumeFallback = resumeState(from: current)
                }
                return
            }
        }
    }

    /// 首帧带 message_id 时创建本轮 emitter：关联任务、补历史、发 turn/start 与用户消息。
    /// 首帧缺失后从后续 status／done 才拿到 mid 时也走这里，保证正文不被丢弃。
    private func beginPromptTurn(
        mid: Int,
        sessionId: String,
        requestId: String,
        text: String,
        images: [MyAILabImageRef],
        runtime: MyAILabSessionRuntime,
        token: UUID
    ) async -> MyAILabTurnEmitter? {
        runtime.associateTask(token: token, mid: mid)
        if !runtime.hasHistory {
            let loaded = await ensureHistoryLoaded(sessionId: sessionId, runtime: runtime)
            if !loaded {
                Diagnostics.shared.log(.warn, "myAILab", "回复流读取历史失败，无法确定轮号 mid=\(mid)")
                return nil
            }
        }
        if Task.isCancelled { return nil }
        let turn = runtime.turnForPrompt(mid: mid)
        let attempt = runtime.noteAttempt(mid: mid)
        let attemptId = "m\(mid):\(attempt)"
        let turnSeq = runtime.seq.next()
        let userSeq = runtime.seq.next()
        runtime.beginLiveState(
            mid: mid,
            token: token,
            turn: turn,
            step: 1,
            attemptId: attemptId,
            startedAfterSeq: userSeq,
            text: "",
            reasoning: ""
        )
        let time = Self.nowMillis()
        let turnStart = MyAILabSemantics.eventItem(
            type: "turn/start",
            seq: turnSeq,
            time: time,
            data: .object(["turn": .number(Double(turn))])
        )
        let userMessage = MyAILabSemantics.userMessageEvent(
            seq: userSeq,
            turn: turn,
            messageId: nil,
            text: text,
            images: images,
            rpcId: requestId,
            time: time
        )
        let emitter = MyAILabTurnEmitter(
            mid: mid,
            sessionId: sessionId,
            turn: turn,
            step: 1,
            attemptId: attemptId,
            startedAfterSeq: userSeq,
            seq: runtime.seq,
            announceStart: true
        )
        var items: [JSONValue] = [turnStart, userMessage]
        items.append(contentsOf: emitter.announceStart())
        runtime.publish(mid: mid, token: token, items: items, liveText: "", liveReasoning: "")
        return emitter
    }

    /// 正常首帧只有一条带 message_id 的 status；缓冲里出现正文/终态或靠 done 才定位时留一条 warn。
    private func logBufferedPromptStart(_ frames: [SSEFrame], source: String, mid: Int) {
        let hasNonStatus = frames.contains { frame in
            let data = Self.frameData(frame)
            let type = data?["type"]?.stringValue ?? frame.event ?? ""
            return type != "status"
        }
        guard source == "done" || hasNonStatus else { return }
        Diagnostics.shared.log(.warn, "myAILab", "回复流首个 status 未带 message_id，缓冲 \(frames.count) 帧后用 \(source) 定位 mid=\(mid)")
    }

    /// 流在拿到 message_id 前结束/断开：服务端通常已建好 assistant 占位行。
    /// 按最后一条 user 之后最近的 assistant 行定位本轮，交给统一的快照核对/续流。
    private func resolvePromptMidFromSnapshot(
        sessionId: String,
        requestId: String,
        text: String,
        runtime: MyAILabSessionRuntime
    ) async -> (mid: Int, fallback: MyAILabGenerating)? {
        do {
            let rows = try await fetchMessages(sessionId)
            runtime.ingestHistory(rows)
            guard let lastUser = rows.lastIndex(where: { row in
                guard row["role"]?.stringValue == "user" else { return false }
                if text.isEmpty { return true }
                return row["content"]?.stringValue == text
            }) else {
                return nil
            }
            // 让后续快照把这条 user 行带上 rpcId，Conversation 才能撤掉乐观气泡。
            if let userId = rows[lastUser]["id"]?.intValue {
                _ = runtime.rememberRpcOverrides([userId: requestId])
            }
            let trailing = rows[(lastUser + 1)...]
            guard let row = trailing.last(where: { $0["role"]?.stringValue == "assistant" }),
                  let mid = row["id"]?.intValue else {
                return nil
            }
            let turn = runtime.turnForPrompt(mid: mid)
            let attempt = runtime.attemptNumbers()[mid] ?? 1
            let content = row["content"]?.stringValue ?? ""
            let status = row["status"]?.stringValue ?? ""
            let fallbackText: String
            if status == "generating", let offset = row["stream_offset"]?.intValue {
                fallbackText = MyAILabSemantics.truncateCodePoints(content, to: offset)
            } else {
                fallbackText = content
            }
            let fallback = MyAILabGenerating(
                mid: mid,
                turn: turn,
                step: 1,
                attemptId: "m\(mid):\(attempt)",
                text: fallbackText,
                reasoning: row["reasoning"]?.stringValue ?? "",
                startedAfterSeq: max(runtime.seq.current - 1, 0),
                time: MyAILabSemantics.parseTimestampMillis(row["created_at"]?.stringValue) ?? 0
            )
            return (mid, fallback)
        } catch {
            Diagnostics.shared.log(.warn, "myAILab", "回复流首帧缺失后取快照定位 mid 失败：\(Self.message(error))")
            return nil
        }
    }

    /// 把 emitter 当前的累计正文转成续流起点。取快照失败时这是最后的兜底。
    private func resumeState(from emitter: MyAILabTurnEmitter) -> MyAILabGenerating {
        MyAILabGenerating(
            mid: emitter.mid,
            turn: emitter.turn,
            step: emitter.step,
            attemptId: emitter.attemptId,
            text: emitter.text,
            reasoning: emitter.reasoning,
            startedAfterSeq: emitter.startedAfterSeq,
            time: Date().timeIntervalSince1970 * 1000
        )
    }

    /// 回复流在 done 前结束：先按 D1 §5／D2 §1.5 重取消息与工具卡快照，
    /// 把界面和本地 seq 对齐到服务端。行仍 generating 就按 mid 续流；行已
    /// done/incomplete/stopped 就采纳快照；行 error/failed 才落失败。终态
    /// status 只是提前提示，不能替代这次核对。快照取不到时退回本地正文续流，
    /// 至少不丢已经显示的部分。
    private func resumeAfterInterruption(sessionId: String, runtime: MyAILabSessionRuntime,
                                         fallback: MyAILabGenerating,
                                         terminal: (state: String, message: String?)? = nil) {
        Task<Void, Never> { [weak self] in
            guard let self, !self.isStopped else { return }
            do {
                async let messageRows = self.fetchMessages(sessionId)
                async let toolItems = self.fetchAllToolCalls(sessionId)
                let rows = try await messageRows
                let tools = try await toolItems
                let conversation = await self.conversation(for: sessionId)
                let finalRow = rows.first {
                    $0["id"]?.intValue == fallback.mid && $0["role"]?.stringValue == "assistant"
                }
                let finalStatus = finalRow?["status"]?.stringValue ?? ""
                let stillGenerating = finalStatus == "generating"
                let meta = self.publishSnapshot(
                    sessionId: sessionId,
                    runtime: runtime,
                    rows: rows,
                    tools: tools,
                    conversation: conversation,
                    rpcOverrides: runtime.rpcOverridesSnapshot(),
                    focusMid: stillGenerating ? fallback.mid : nil
                )
                guard !Task.isCancelled, !self.isStopped else { return }
                Diagnostics.shared.log(.warn, "myAILab", "回复流核对快照 mid=\(fallback.mid) state=\(terminal?.state ?? "无终态") row=\(finalStatus.isEmpty ? "无" : finalStatus)")
                if let generating = meta.generating, generating.mid == fallback.mid,
                   !meta.usedLiveOverride, !runtime.hasStreamTask(mid: generating.mid) {
                    self.ensureResumeTask(sessionId: sessionId, runtime: runtime, generating: generating)
                    return
                } else if stillGenerating, !meta.usedLiveOverride,
                          !runtime.hasStreamTask(mid: fallback.mid) {
                    // 极长会话的快照窗口可能不包含活跃行；仍按本地状态把续流接上。
                    // 快照没带 activeAttempt 时，界面需要一条 start 帧才会重新建流式气泡。
                    self.ensureResumeTask(
                        sessionId: sessionId, runtime: runtime, generating: fallback, announceStart: true
                    )
                    return
                }
                let terminalFailure = terminal?.state == "failed" || terminal?.state == "timeout"
                let rowFailure = finalStatus == "error" || finalStatus == "failed" || finalStatus == "timeout"
                if !stillGenerating, rowFailure || (finalStatus.isEmpty && terminalFailure) {
                    let message: String
                    if let terminal, let text = terminal.message, !text.isEmpty {
                        message = text
                    } else {
                        message = "生成失败"
                    }
                    self.publishResumeFailure(
                        runtime: runtime,
                        turn: meta.midTurns[fallback.mid] ?? fallback.turn,
                        message: message
                    )
                }
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                Diagnostics.shared.log(.warn, "myAILab", "回复流中断后重取快照失败，按本地正文续流：\(Self.message(error))")
                guard !Task.isCancelled, !self.isStopped,
                      !runtime.hasStreamTask(mid: fallback.mid) else { return }
                self.ensureResumeTask(sessionId: sessionId, runtime: runtime, generating: fallback)
            }
        }
    }

    private func handleDuplicate(
        sessionId: String,
        requestId: String,
        text: String,
        images: [MyAILabImageRef],
        duplicate: MyAILabDuplicateError
    ) async throws {
        let rows = try await fetchMessages(sessionId)
        let tools = try await fetchAllToolCalls(sessionId)
        let conversation = await conversation(for: sessionId)
        let runtime = runtime(for: sessionId)
        let overrides = duplicateRpcOverrides(
            rows: rows,
            requestId: requestId,
            duplicate: duplicate,
            text: text,
            images: images
        )
        let rpcOverrides = runtime.rememberRpcOverrides(overrides)
        let accepted = duplicate.state == "accepted"
        let meta = publishSnapshot(
            sessionId: sessionId,
            runtime: runtime,
            rows: rows,
            tools: tools,
            conversation: conversation,
            rpcOverrides: rpcOverrides,
            focusMid: accepted ? duplicate.messageId : nil
        )
        if accepted {
            if let generating = meta.generating, generating.mid == duplicate.messageId,
               !meta.usedLiveOverride, !runtime.hasStreamTask(mid: generating.mid) {
                ensureResumeTask(sessionId: sessionId, runtime: runtime, generating: generating)
            } else if !runtime.hasStreamTask(mid: duplicate.messageId),
                      let fallback = fallbackGenerating(mid: duplicate.messageId, rows: rows, meta: meta, runtime: runtime) {
                ensureResumeTask(
                    sessionId: sessionId,
                    runtime: runtime,
                    generating: fallback,
                    announceStart: meta.generating?.mid != duplicate.messageId
                )
            }
        } else if let generating = meta.generating, generating.mid != duplicate.messageId,
                  !meta.usedLiveOverride, !runtime.hasStreamTask(mid: generating.mid) {
            // done/error 时绝不假装 duplicate 那条还在流；其它仍在生成的行照常续流。
            ensureResumeTask(sessionId: sessionId, runtime: runtime, generating: generating)
        }
    }

    private func duplicateRpcOverrides(
        rows: [JSONValue],
        requestId: String,
        duplicate: MyAILabDuplicateError,
        text: String,
        images: [MyAILabImageRef]
    ) -> [Int: String] {
        // continue 不产生新的 user 消息；把前一条 user 挂到这次 requestId 上是错配。
        if duplicate.endpoint == "chat_continue" { return [:] }
        if duplicate.messageId > 0,
           let index = rows.lastIndex(where: { $0["id"]?.intValue == duplicate.messageId }) {
            if let user = rows[..<index].last(where: { $0["role"]?.stringValue == "user" }),
               let id = user["id"]?.intValue {
                return [id: requestId]
            }
        }
        let match = rows.last { row in
            guard row["role"]?.stringValue == "user" else { return false }
            if !text.isEmpty {
                let stored = (row["content"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return stored == text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return (row["attachments"]?.arrayValue?.count ?? 0) == images.count
        }
        if let id = match?["id"]?.intValue { return [id: requestId] }
        return [:]
    }

    private func publishSnapshot(
        sessionId: String,
        runtime: MyAILabSessionRuntime,
        rows: [JSONValue],
        tools: [JSONValue],
        conversation: JSONValue?,
        rpcOverrides: [Int: String],
        focusMid: Int?
    ) -> MyAILabSnapshotResult {
        storeHistory(sessionId, messages: rows, toolCalls: tools)
        let attemptNumbers = runtime.attemptNumbers()
        let meta = runtime.publishSnapshotAtomically { overrides in
            let options = MyAILabSnapshotOptions(
                maxMessages: 25,
                title: conversation?["title"]?.stringValue,
                selection: self.selection(for: sessionId, conversation: conversation),
                overrides: overrides,
                attemptNumbers: attemptNumbers,
                minAsOfSeq: max(runtime.seq.current - 1, 0),
                rpcOverrides: rpcOverrides,
                focusMid: focusMid
            )
            return MyAILabSemantics.snapshot(messages: rows, toolCalls: tools, options: options)
        }
        runtime.applySnapshotMetadata(meta)
        return meta
    }

    private func fallbackGenerating(
        mid: Int,
        rows: [JSONValue],
        meta: MyAILabSnapshotResult,
        runtime: MyAILabSessionRuntime
    ) -> MyAILabGenerating? {
        guard mid > 0 else { return nil }
        let row = rows.first {
            $0["role"]?.stringValue == "assistant" && $0["id"]?.intValue == mid
        }
        let turn: Int
        if let known = meta.midTurns[mid] {
            turn = known
        } else if meta.turnCount > 0 {
            let lastTurnHasAssistant = meta.midTurns.values.contains(meta.turnCount)
            turn = lastTurnHasAssistant ? meta.turnCount + 1 : meta.turnCount
        } else {
            turn = 1
        }
        let content = row?["content"]?.stringValue ?? ""
        let text: String
        if let offset = row?["stream_offset"]?.intValue {
            text = MyAILabSemantics.truncateCodePoints(content, to: offset)
        } else {
            text = content
        }
        let attempt = runtime.attemptNumbers()[mid] ?? 1
        return MyAILabGenerating(
            mid: mid,
            turn: turn,
            step: 1,
            attemptId: "m\(mid):\(attempt)",
            text: text,
            reasoning: row?["reasoning"]?.stringValue ?? "",
            startedAfterSeq: max(meta.nextSeq - 1, 0),
            time: MyAILabSemantics.parseTimestampMillis(row?["created_at"]?.stringValue) ?? 0
        )
    }

    private func ensureHistoryLoaded(sessionId: String, runtime: MyAILabSessionRuntime) async -> Bool {
        if runtime.hasHistory { return true }
        // 还没落库的本地占位会话没有历史可读，按空历史继续（轮号从 1 起）。
        if isPending(sessionId) {
            runtime.ingestHistory([])
            return true
        }
        for attempt in 0..<3 {
            if Task.isCancelled { return false }
            do {
                let rows = try await fetchMessages(sessionId)
                runtime.ingestHistory(rows)
                return true
            } catch is CancellationError {
                return false
            } catch {
                if Task.isCancelled { return false }
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }
        return false
    }

    private func answerEvent(_ args: JSONValue) async throws -> JSONValue {
        guard args["clientId"]?.stringValue == eventsBus.clientId else {
            throw CallError(code: "internal", message: "myAILab 事件客户端不匹配")
        }
        guard let eventId = args["eventId"]?.stringValue else {
            throw invalidArguments("$events/result")
        }
        let outcome = args["outcome"]
        guard outcome?["kind"]?.stringValue == "result" else {
            return .object(["ok": .bool(true)])
        }
        let answers = outcome?["value"]?["answers"]?.arrayValue ?? []
        _ = try await http.answer(callId: eventId, body: .object(["answers": .array(answers)]))
        eventsBus.publish(MyAILabSemantics.questionCancel(eventId))
        return .object(["ok": .bool(true)])
    }

    private func publish(output: MyAILabTurnOutput, emitter: MyAILabTurnEmitter, mid: Int,
                         runtime: MyAILabSessionRuntime, token: UUID) {
        runtime.publish(mid: mid, token: token, items: output.items, liveText: emitter.text, liveReasoning: emitter.reasoning)
        if output.done { noteDone(emitter: emitter) }
        if let question = output.question { eventsBus.publish(question) }
        for cancel in output.cancels { eventsBus.publish(MyAILabSemantics.questionCancel(cancel)) }
    }

    /// 落定后用 done.model／done.provider_id 回填本地选择，避免继续回显请求值（D2 §2.5）。
    private func noteDone(emitter: MyAILabTurnEmitter) {
        guard let model = emitter.finalModel, !model.isEmpty else { return }
        lock.lock()
        let existing = selections[emitter.sessionId]
        let mappedProvider = modelProviders[model]
        lock.unlock()
        var provider = emitter.finalProviderId ?? ""
        if provider.isEmpty {
            if let mappedProvider {
                provider = mappedProvider
            } else if let existing, existing["model"]?.stringValue == model,
                      let existingProvider = existing["provider"]?.stringValue {
                provider = existingProvider
            }
        }
        let selection: JSONValue = .object([
            "provider": .string(provider),
            "model": .string(model)
        ])
        lock.lock()
        selections[emitter.sessionId] = selection
        lastSelection = selection
        lock.unlock()
    }

    // MARK: - 工具

    private static func frameData(_ frame: SSEFrame) -> JSONValue? {
        guard !frame.data.isEmpty, let value = try? JSONValue(data: Data(frame.data.utf8)) else { return nil }
        return value
    }

    private static func nowMillis() -> Double {
        Date().timeIntervalSince1970 * 1000
    }

    private static func message(_ error: Error) -> String {
        if let described = (error as? LocalizedError)?.errorDescription, !described.isEmpty { return described }
        return error.localizedDescription
    }
}

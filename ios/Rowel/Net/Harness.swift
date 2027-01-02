/// Typed calls into dsh over `HarnessTransport` (currently `DshTransport`),
/// and deliberately thin: a layer over the transport's `call` and `open` that
/// carries dsh's own API unchanged, its vocabulary grows with whatever plugins
/// a person has mounted, and a Swift mirror of every payload would be stale the
/// first time someone installs one. What is worth typing is the endpoints this
/// app actually uses, so a typo becomes a compile error instead of a runtime
/// `gateway/not-found`.
///
/// dsh checks argument names exactly — one too many or too few is
/// `gateway/arguments-invalid` — and the shapes here were written against what
/// a real dsh answers: `RowelTests/Fixtures/dsh-0.2/` holds those answers as
/// checked-in recordings, and the tests decode them.

import Foundation

/// The one thing `Harness` needs from the world: a way to call an endpoint and
/// a way to open a stream.
///
/// A protocol rather than one concrete transport for one reason — the write
/// paths that used it were mostly *failure* handling, and a rollback that has
/// never been run is a rollback nobody has checked. Tests hand in a transport
/// that fails on demand; the app hands in the dsh transport and nothing else
/// changes.
public protocol HarnessTransport: Sendable {
    @discardableResult
    func call(_ endpoint: String, _ args: JSONValue) async throws -> JSONValue
    func open(_ endpoint: String, _ args: JSONValue) async -> TunnelStream
}

public struct Harness: Sendable {
    let transport: any HarnessTransport

    public init(transport: any HarnessTransport) {
        self.transport = transport
    }

    // MARK: - Machine

    /// Browse the machine's filesystem for a folder to start a conversation in.
    ///
    /// dsh answers this only when its profile composes the browsing picker
    /// (`@deepseek-ai/dsh-host-directory-picker-browse`); the default web profile
    /// serves the native one and answers `directory-picker/unavailable`.
    public func listDirectory(path: String?) async throws -> DirectoryListing {
        let value = try await transport.call("directoryPicker/list", .object(dropping: ["path": path.map(JSONValue.string)]))
        return DirectoryListing(
            path: value["path"]?.stringValue ?? "/",
            home: value["home"]?.stringValue ?? "/",
            crumbs: Harness.entries(value["crumbs"]),
            entries: Harness.entries(value["entries"]),
            truncated: value["truncated"]?.boolValue ?? false
        )
    }

    private static func entries(_ value: JSONValue?) -> [DirectoryEntry] {
        (value?.arrayValue ?? []).compactMap { entry in
            guard let path = entry["path"]?.stringValue else { return nil }
            return DirectoryEntry(
                name: entry["name"]?.stringValue ?? (path as NSString).lastPathComponent,
                path: path,
                hidden: entry["hidden"]?.boolValue ?? false
            )
        }
    }

    // MARK: - Machine-wide streams

    /// Approvals and questions waiting on a person, and what changes in the
    /// session list. The first item is `ready`, carrying the `clientId` every
    /// answer from this stream must name. See docs/dsh-0.2-protocol.md §5.
    public func events() async -> TunnelStream {
        await transport.open("$events", .emptyObject)
    }

    /// The machine's workspaces and its archived set: a `baseline`, then
    /// changes. Reopened after every reconnect, which always starts with a
    /// fresh baseline.
    public func followWorkspaces() async -> TunnelStream {
        await transport.open("workspace/follow", .emptyObject)
    }

    /// Projection changes for every session dsh has loaded: a `baseline`
    /// (`value.projections`), then `projection` frames whose `changes` array
    /// carries the keys that changed. No current call site; kept as the only
    /// future attachment point.
    public func followControl() async -> TunnelStream {
        await transport.open("session/control", .emptyObject)
    }

    // MARK: - Sessions

    /// Every persisted conversation, subagents included.
    public func listSessions() async throws -> [SessionSummary] {
        let value = try await transport.call("session/list", .object(["_request": .emptyObject]))
        return (value["items"]?.arrayValue ?? []).compactMap(SessionSummary.init)
    }

    /// Follow one conversation: a snapshot of its tail page, then every event,
    /// and — with `assistantStream` — the model's output as it is written.
    ///
    /// dsh cannot resume a follow from a position: every open answers with a
    /// fresh snapshot, which the caller swaps in for what it held.
    /// - Parameter parent: for a subagent's own conversation, the session
    ///   that spawned it and how — dsh reads a child only through its parent.
    public func follow(sessionId: String, parent: SubagentParent? = nil, maxMessages: Int) async -> TunnelStream {
        await transport.open("session/follow", .object(["request": .object([
            "address": Harness.address(sessionId, parent: parent),
            "assistantStream": .bool(true),
            "maxMessages": .number(Double(maxMessages)),
        ])]))
    }

    /// One page of a conversation's log, older than `beforeSeq`.
    /// dsh 0.4 serves this as `session/events` (the former `session/page`
    /// is gone); request and answer shapes are unchanged, plus a `cursor`.
    /// - Parameter throughSeq: the cursor of the snapshot being paged back
    ///   from, which pins the page to the same log the snapshot read.
    public func page(sessionId: String, parent: SubagentParent? = nil, throughSeq: Int, beforeSeq: Int?, maxMessages: Int) async throws -> JSONValue {
        try await transport.call("session/events", .object(["request": .object(dropping: [
            "address": Harness.address(sessionId, parent: parent),
            "throughSeq": .number(Double(throughSeq)),
            "beforeSeq": beforeSeq.map { JSONValue.number(Double($0)) },
            "maxMessages": .number(Double(maxMessages)),
        ])]))
    }

    /// Where a conversation lives, in dsh's terms. A subagent's has to name
    /// its parent: addressed as a plain session it answers
    /// `session/agent-busy` (docs/dsh-0.2-protocol.md §4.1).
    static func address(_ sessionId: String, parent: SubagentParent? = nil) -> JSONValue {
        guard let parent else {
            return .object(["kind": .string("session"), "sessionId": .string(sessionId)])
        }
        return .object([
            "kind": .string("subagent"),
            "parentSessionId": .string(parent.id),
            "childSessionId": .string(sessionId),
            "mode": .string(parent.mode),
        ])
    }

    // MARK: - Rearranging the sidebar
    //
    // Seven of dsh's `workspace/*` endpoints. The two reordering ones are left
    // out on purpose: this app sorts by what was touched most recently, so a
    // manual order written to the Mac would change nothing on any screen here,
    // and a conversation belongs to the workspace whose path is its working
    // directory — there is no moving it between workspaces to offer.

    /// Adopt an existing directory as a workspace. Asking twice for the same
    /// folder answers with the workspace already there.
    ///
    /// - Returns: the workspace, and whether this call is what made it.
    public func createWorkspace(path: String) async throws -> (workspace: Workspace, created: Bool) {
        let value = try await transport.call("workspace/create", .object(["request": .object(["path": .string(path)])]))
        guard let made = value["workspace"].flatMap(Workspace.init) else {
            throw CallError(code: "internal", message: "The Mac made a workspace but didn’t say which.")
        }
        return (made, value["created"]?.boolValue ?? true)
    }

    /// Rename a workspace. A title another workspace carries is refused with
    /// `workspace-name-conflict`, whose message is worth showing verbatim.
    public func renameWorkspace(id: String, title: String) async throws -> Workspace {
        let value = try await transport.call("workspace/rename", .object(["request": .object([
            "workspaceId": .string(id),
            "title": .string(title),
        ])]))
        guard let renamed = value["workspace"].flatMap(Workspace.init) else {
            throw CallError(code: "internal", message: "The Mac renamed the workspace but didn’t say what to.")
        }
        return renamed
    }

    /// Remove a workspace registration — only the grouping. The directory, its
    /// files and every conversation it held survive; they stop being grouped.
    public func deleteWorkspace(id: String) async throws {
        try await transport.call("workspace/delete", .object(["request": .object(["workspaceId": .string(id)])]))
    }

    /// The agent presets this machine can start a conversation as, each with
    /// id, name, description, and whether it is the default.
    public func presets() async throws -> [AgentPreset] {
        let value = try await transport.call("agentPresets/list", .emptyObject)
        return (value["presets"]?.arrayValue ?? []).compactMap { entry in
            guard let id = entry["id"]?.stringValue else { return nil }
            return AgentPreset(
                id: id,
                name: entry["name"]?.stringValue ?? id,
                detail: entry["description"]?.stringValue ?? "",
                isDefault: entry["isDefault"]?.boolValue ?? false
            )
        }
    }

    /// Every plugin mounted in the machine's dsh, running or not.
    public func pluginInventory() async throws -> [PluginEntry] {
        let value = try await transport.call("pluginInventory/list", .emptyObject)
        return (value["entries"]?.arrayValue ?? []).compactMap { entry in
            guard let id = entry["entryId"]?.stringValue else { return nil }
            return PluginEntry(
                id: id,
                module: entry["moduleName"]?.stringValue ?? id,
                enabled: entry["enabled"]?.boolValue ?? false,
                phase: entry["fiberPhase"]?.stringValue
            )
        }
    }

    /// Start a conversation, in a folder or a workspace.
    public func createSession(cwd: String?, workspaceId: String? = nil, agentPreset: String? = nil, sessionId: String? = nil) async throws -> String {
        let value = try await transport.call("session/create", .object(["request": .object(dropping: [
            "cwd": cwd.map(JSONValue.string),
            "sessionId": sessionId.map(JSONValue.string),
            "workspaceId": workspaceId.map(JSONValue.string),
            "agentPreset": agentPreset.map(JSONValue.string),
        ])]))
        guard let id = value["sessionId"]?.stringValue else {
            throw CallError(code: "internal", message: "The Mac created a conversation but didn’t say which.")
        }
        return id
    }

    /// Send a message.
    ///
    /// - Parameters:
    ///   - requestId: names this message for good. dsh logs it on the message
    ///     (`source.rpcId`), which is how the copy shown before the machine
    ///     answered is matched to the real one. dsh also ignores a second send
    ///     under the same id — but not in the moment between a turn claiming
    ///     the message and logging it (docs/dsh-0.2-protocol.md §7.1), so a
    ///     send whose answer was lost is checked against the log, not resent.
    ///   - steer: interrupt the running turn; otherwise queue behind it.
    ///   - parent: 子代理会话的父会话。DSH 源码（dsh-api-session-controller/src/agent.ts
    ///     `apiSessionSubagentOwnershipError`）把子代理会话交给 subagent routing 持有，按普通
    ///     session 用 `session/prompt` 寻址必答 `session/agent-busy`；dsh web 客户端对这类会话
    ///     改走 `subagents/prompt`（dsh-api-session-controller/src/client/sessions/session.ts），
    ///     iOS 照同一口径分流。
    public func prompt(sessionId: String, requestId: String, text: String, images: [PromptImage] = [], steer: Bool, parent: SubagentParent? = nil) async throws {
        var content: [JSONValue] = []
        if !text.isEmpty {
            content.append(.object(["type": .string("text"), "text": .string(text)]))
        }
        for image in images {
            content.append(.object(dropping: [
                "type": .string("image"),
                "mediaType": .string(image.mediaType),
                "data": .string(image.base64),
                "name": image.name.map(JSONValue.string),
            ]))
        }
        if parent != nil {
            // 子代理分支：subagents/prompt 的 descriptor 只有一个 object 参数叫 request，
            // 必须包在 {"request": {...}} 里（网关 assertExactArguments 要求字段逐字匹配）。
            // 内部字段：requestId／childSessionId／delivery／content／clientTimeZone，
            // content 与上面普通分支同一份（图片已是 base64 inline）。
            try await transport.call("subagents/prompt", .object(["request": .object([
                "requestId": .string(requestId),
                "childSessionId": .string(sessionId),
                "delivery": .string(steer ? "steer" : "queue"),
                "content": .array(content),
                "clientTimeZone": .string(TimeZone.current.identifier),
            ])]))
            return
        }
        try await transport.call("session/prompt", .object(["request": .object([
            "requestId": .string(requestId),
            "sessionId": .string(sessionId),
            "mode": .string(steer ? "steer" : "queue"),
            "content": .array(content),
            "clientTimeZone": .string(TimeZone.current.identifier),
        ])]))
    }

    /// Stop the running turn.
    ///
    /// 子代理会话按普通 session 走 `session/cancel` 会被 subagent routing 拒绝
    /// （源码 dsh-api-session-controller/src/agent.ts 的 `apiSessionSubagentOwnershipError`，
    /// 症状 `session/agent-busy`），因此按 dsh web 客户端口径改调 `subagents/interruptByUser`，
    /// 参数就是子代理自己的 sessionId，不需要父会话或 spawn mode。
    public func cancel(sessionId: String, parent: SubagentParent? = nil) async throws {
        if parent != nil {
            // DSH 网关要求 args 恰好是一个 plain-object：单参数方法按参数名打包成对象。
            // 直接传字符串会报 gateway/internal「Remote payload must contain exactly one plain-object args field」。
            try await transport.call("subagents/interruptByUser", .object(["childSessionId": .string(sessionId)]))
            return
        }
        try await transport.call("session/cancel", .object(["request": .object(["sessionId": .string(sessionId)])]))
    }

    /// Run one slash command against a session. Nothing reaches the model.
    ///
    /// `commands/execute`, because `session/prompt` does not parse commands: a
    /// prompt whose text is `/permission` lands in the log as words and starts a
    /// turn. Command dispatch is the client's job — the browser's composer
    /// calls this same endpoint.
    ///
    /// - Returns: what the command said, or nil when the machine answered with
    ///   no result (no such command mounted).
    public func command(sessionId: String, line: String) async throws -> String? {
        let value = try await transport.call("commands/execute", .object([
            "agentId": .string(sessionId),
            "line": .string(line),
            "submittedAttachments": .array([]),
        ]))
        guard let result = value["result"] else { return nil }
        let said = result["text"]?.stringValue
        if result["kind"]?.stringValue == "error" {
            // The command ran and refused; its own words name the reason.
            throw CallError(code: "command-error", message: said ?? "The Mac refused that command.")
        }
        return said ?? ""
    }

    /// Branch a conversation, keeping its history up to now.
    ///
    /// - Returns: the new session's id.
    public func fork(sessionId: String) async throws -> String {
        let value = try await transport.call("session/fork", .object(["request": .object(["sessionId": .string(sessionId)])]))
        guard let id = value["sessionId"]?.stringValue else {
            throw CallError(code: "internal", message: "The Mac branched the conversation but didn’t say where to.")
        }
        return id
    }

    /// Take a conversation out of the list without destroying it. A workspace
    /// operation: the session is intact and the Mac can bring it back.
    public func archive(sessionId: String) async throws {
        try await transport.call("workspace/archiveSession", .object(["request": .object(["sessionId": .string(sessionId)])]))
    }

    /// Put an archived conversation back in the list.
    public func unarchive(sessionId: String) async throws {
        try await transport.call("workspace/unarchiveSession", .object(["request": .object(["sessionId": .string(sessionId)])]))
    }

    /// 置顶一条未归档会话：它会排到列表最前。
    public func pin(sessionId: String) async throws {
        try await transport.call("workspace/pinSession", .object(["request": .object(["sessionId": .string(sessionId)])]))
    }

    /// 取消置顶，会话回到它原本的分组位置。
    public func unpin(sessionId: String) async throws {
        try await transport.call("workspace/unpinSession", .object(["request": .object(["sessionId": .string(sessionId)])]))
    }

    /// The machine's access presets: the ones a conversation can be switched
    /// to, and what new conversations start as.
    ///
    /// The first half is here because dsh's `permissions` projection names
    /// only the preset a conversation is on, not the others it could be on.
    /// The second is not a session's projection at all — it is about
    /// conversations that do not exist yet.
    public func permissionPresets() async throws -> (options: [PermissionChoice.Option], defaults: PermissionChoice?) {
        let value = try await transport.call("permissionPresets/catalog", .emptyObject)
        let defaults = value["defaultPreset"]?.stringValue.map {
            PermissionChoice(current: $0, options: PermissionChoice.options(value["defaultOptions"] ?? value["options"]))
        }
        return (PermissionChoice.options(value["options"]), defaults)
    }

    /// Change what new conversations start as.
    ///
    /// Two calls, because the settings are written with optimistic
    /// concurrency: read the namespace's revision, then patch against it. A
    /// stale revision is refused rather than overwriting whoever changed it in
    /// between — most likely the person at the Mac. A conversation that is
    /// already running is changed with `/permission` (`command`) instead.
    public func setPermission(_ preset: String) async throws {
        let described = try await transport.call("settings/describe", .emptyObject)
        let revision = (described["namespaces"]?.arrayValue ?? [])
            .first { $0["ns"]?.stringValue == "permission" }?["revision"]?.intValue
        try await transport.call("settings/update", .object(dropping: [
            "ns": .string("permission"),
            "patch": .object(["defaultPreset": .string(preset)]),
            "expectedRevision": revision.map { JSONValue.number(Double($0)) },
        ]))
    }

    /// Set a session's title by hand.
    public func rename(sessionId: String, title: String) async throws {
        try await transport.call("session/rename", .object(["request": .object([
            "sessionId": .string(sessionId),
            "title": .string(title),
        ])]))
    }

    /// Search the message surface across conversations.
    ///
    /// dsh 0.4 streams search as `session/searchStream`: `matches` frames carry
    /// ranked hits, then one `done` frame carries `hasMore`. A machine without
    /// a search index sends only `done` with `available: false`, not an error.
    public func search(query: String) async throws -> (hits: [SearchHit], hasMore: Bool) {
        let stream = await transport.open("session/searchStream", .object(["request": .object(["query": .string(query)])]))
        defer { stream.cancel() }
        var hits: [SearchHit] = []
        var hasMore = false
        for try await frame in stream.items {
            switch frame["type"]?.stringValue {
            case "matches":
                for item in frame["items"]?.arrayValue ?? [] {
                    guard let id = item["sessionId"]?.stringValue else { continue }
                    hits.append(SearchHit(id: id, snippet: item["snippet"]?.stringValue ?? ""))
                }
            case "done":
                hasMore = frame["hasMore"]?.boolValue ?? false
                return (hits, hasMore)
            default:
                break
            }
        }
        return (hits, hasMore)
    }

    /// Edit, remove, or steer one queued message.
    public func updateQueue(sessionId: String, itemId: String, action: QueueAction) async throws {
        var payload: JSONValue = .object(["kind": .string(action.kind)])
        if case .edit(let text) = action {
            payload = .object([
                "kind": .string("edit"),
                "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            ])
        }
        try await transport.call("session/updateQueue", .object(["request": .object([
            "sessionId": .string(sessionId),
            "itemId": .string(itemId),
            "action": payload,
        ])]))
    }

    /// Fetch one image referenced by a message, as base64.
    ///
    /// dsh validates the whole reference: an id alone is rejected as
    /// `gateway/input-invalid`, so the missing size fields are refused here
    /// instead of being invented as zeroes. myAILab reads by attachment id and
    /// accepts references without bytes or dimensions.
    public func attachment(sessionId: String, attachment: ImageAttachment) async throws -> (mediaType: String, base64: String) {
        // dsh 网关要求 bytes/width/height 齐全；myAILab 按 attachmentId 回读，
        // 字节数与宽高都可缺（D1 §7.4 width/height 可为 null）。
        let sparseAllowed = (transport as? any RowelTransport)?.connectionKind == .myAILab
        if !sparseAllowed {
            guard attachment.bytes != nil, attachment.width != nil, attachment.height != nil else {
                throw AttachmentRequestError.incompleteReference(attachment.id)
            }
        }
        let reference: JSONValue = .object(dropping: [
            "attachmentId": .string(attachment.id),
            "mediaType": .string(attachment.mediaType),
            "bytes": attachment.bytes.map { .number(Double($0)) },
            "width": attachment.width.map { .number(Double($0)) },
            "height": attachment.height.map { .number(Double($0)) },
        ])
        let value = try await transport.call("session/attachment", .object(["request": .object([
            "sessionId": .string(sessionId),
            "attachment": reference,
        ])]))
        return (
            value.path("attachment", "mediaType")?.stringValue ?? attachment.mediaType,
            value["data"]?.stringValue ?? ""
        )
    }

    /// The current projections of one session: title, stats, permissions,
    /// model selection, subagents and the rest (docs/dsh-0.2-protocol.md §6).
    public func projections(sessionId: String) async throws -> JSONValue {
        let value = try await transport.call("session/projections", .object(["request": .object(["sessionId": .string(sessionId)])]))
        return value["values"] ?? .emptyObject
    }

    /// Read one session's passive live state: whether a live agent exists and
    /// whether a turn is running (`session/state`).
    public func state(sessionId: String) async throws -> SessionLiveState {
        let value = try await transport.call("session/state", .object(["request": .object(["sessionId": .string(sessionId)])]))
        return SessionLiveState(
            active: value["active"]?.boolValue ?? false,
            running: value["running"]?.boolValue ?? false
        )
    }

    /// The children this session spawned.
    ///
    /// dsh has no listing endpoint for this. The parent's `subagentCatalog`
    /// projection names its children and how they run; the session list says
    /// which are live and which spawned children of their own.
    public func subagents(parentSessionId: String) async throws -> (children: [SubagentChild], available: Bool) {
        async let values = projections(sessionId: parentSessionId)
        async let rows = listSessions()
        let catalog = (try await values)["subagentCatalog"]?.arrayValue ?? []
        let sessions = try await rows
        let children = catalog.compactMap { entry -> SubagentChild? in
            guard let id = entry["id"]?.stringValue else { return nil }
            let row = sessions.first { $0.id == id }
            return SubagentChild(
                catalog: entry,
                running: row?.running ?? false,
                hasChildren: sessions.contains { $0.isSubagent && $0.parentSessionId == id }
            )
        }
        return (children, true)
    }

    /// The skills available in a session. Per session: skills can be scoped.
    public func skills(sessionId: String) async throws -> [SlashCommand] {
        let value = try await transport.call("skills/list", .object(["request": .object(["sessionId": .string(sessionId)])]))
        return (value["skills"]?.arrayValue ?? []).compactMap { SlashCommand($0) }
    }

    /// The commands the machine will run for a session: `/permission`,
    /// `/compact`, `/goal`, and whatever a mounted plugin registers. Different
    /// from skills: a skill is text the model reads, a command is something the
    /// machine executes.
    public func commands(sessionId: String) async throws -> [SlashCommand] {
        let value = try await transport.call("commands/list", .object(["agentId": .string(sessionId)]))
        return (value.arrayValue ?? []).compactMap(SlashCommand.init(command:))
    }

    /// 删掉待发区的一条。
    public func removeQueued(sessionId: String, itemId: String) async throws {
        try await updateQueue(sessionId: sessionId, itemId: itemId, action: .remove)
    }

    /// 立刻插进当前轮次（桌面上的「发送」）。
    public func steerQueued(sessionId: String, itemId: String) async throws {
        try await updateQueue(sessionId: sessionId, itemId: itemId, action: .steer)
    }

    /// 改待发区一条的文本。
    public func editQueued(sessionId: String, itemId: String, text: String) async throws {
        try await updateQueue(sessionId: sessionId, itemId: itemId, action: .edit(text))
    }

    // MARK: - Models

    /// The models this session can switch to, with the one it is on.
    ///
    /// The catalog is the machine's; which model the session is on is its
    /// `modelSelection` projection — the next turn's choice, else the last.
    public func models(sessionId: String) async throws -> ModelCatalog {
        async let catalog = transport.call("models/catalog", .emptyObject)
        async let values = projections(sessionId: sessionId)
        let selection = (try? await values)?["modelSelection"]
        let chosen = [selection?["next"], selection?["lastUsed"]]
            .compactMap { $0 }
            .first { $0["model"]?.stringValue?.isEmpty == false }
        return Harness.catalog(try await catalog, current: chosen)
    }

    /// Every model the machine can route to, independent of any session.
    public func machineModels() async throws -> ModelCatalog {
        Harness.catalog(try await transport.call("models/catalog", .emptyObject), current: nil)
    }

    /// Read a `models/catalog` answer. `current` overrides the machine's
    /// default with a session's own selection.
    static func catalog(_ value: JSONValue, current chosen: JSONValue?) -> ModelCatalog {
        var options: [ModelOption] = []
        var efforts: [String: [ReasoningEffort]] = [:]
        var defaultEfforts: [String: String] = [:]
        for group in value["groups"]?.arrayValue ?? [] {
            let provider = group["id"]?.stringValue ?? ""
            let providerName = group["name"]?.stringValue ?? provider
            for model in group["models"]?.arrayValue ?? [] {
                guard let id = model["id"]?.stringValue else { continue }
                let option = ModelOption(
                    provider: provider,
                    providerName: providerName,
                    model: id,
                    name: model["name"]?.stringValue ?? id,
                    description: model["description"]?.stringValue
                )
                options.append(option)
                // Absent for models that do not reason on demand, which is why
                // the picker keys off "is this list empty" rather than a flag.
                let levels = (model.path("reasoning", "efforts")?.arrayValue ?? []).compactMap { entry -> ReasoningEffort? in
                    guard let id = entry["id"]?.stringValue else { return nil }
                    return ReasoningEffort(id: id, name: entry["name"]?.stringValue ?? id)
                }
                if !levels.isEmpty {
                    efforts[option.id] = levels
                    defaultEfforts[option.id] = model.path("reasoning", "defaultEffort")?.stringValue
                }
            }
        }
        let machineDefault = value["default"]
        let selected = chosen ?? machineDefault
        func option(for selection: JSONValue?) -> ModelOption? {
            guard let model = selection?["model"]?.stringValue else { return nil }
            let provider = selection?["provider"]?.stringValue
            // myAILab 可能只给 model 不给 provider：先按 provider+model 精确匹配，
            // 再按 model 匹配目录项，最后才退回一个合成选项。
            if let provider, !provider.isEmpty,
               let exact = options.first(where: { $0.model == model && $0.provider == provider }) {
                return exact
            }
            if let byModel = options.first(where: { $0.model == model }) {
                return byModel
            }
            return ModelOption(
                provider: provider ?? "",
                providerName: provider ?? "",
                model: model,
                name: model,
                description: nil
            )
        }
        let current = option(for: selected)
        let failures = (value["failures"]?.arrayValue ?? []).map { failure in
            let name = failure["name"]?.stringValue ?? failure["id"]?.stringValue ?? "a provider"
            return "\(name): \(failure["message"]?.stringValue ?? "could not be reached")"
        }
        return ModelCatalog(
            current: current,
            options: options,
            failures: failures,
            efforts: efforts,
            defaultEfforts: defaultEfforts,
            currentEffort: selected?["reasoningEffort"]?.stringValue,
            defaultOption: option(for: machineDefault)
        )
    }

    /// Switch this session's model. Subagents are addressed through their own
    /// endpoint (generic `session/selectModel` rejects them); only a continuable
    /// subagent can be resumed, which the caller gates.
    public func selectModel(sessionId: String, option: ModelOption, reasoningEffort: String? = nil,
                            parent: SubagentParent? = nil) async throws {
        if parent != nil {
            try await transport.call("subagents/selectModelByUser", .object(["request": .object(dropping: [
                "childSessionId": .string(sessionId),
                "provider": .string(option.provider),
                "model": .string(option.model),
                "reasoningEffort": reasoningEffort.map(JSONValue.string),
            ])]))
            return
        }
        try await transport.call("session/selectModel", .object(["request": .object(dropping: [
            "sessionId": .string(sessionId),
            "provider": .string(option.provider),
            "model": .string(option.model),
            "reasoningEffort": reasoningEffort.map(JSONValue.string),
        ])]))
    }

    // MARK: - Answering the agent
    //
    // Both answers go to `$events/result`, as this app's own `$events` client:
    // `clientId` is the one the stream that delivered the request was given,
    // `eventId` is the request's. The first answer from any client wins; one
    // that arrives after is accepted and changes nothing (docs/dsh-0.2-protocol.md §5.4).

    /// Allow or refuse one tool call.
    public func answerApproval(_ request: ApprovalRequest, allow: Bool) async throws {
        try await answer(clientId: request.clientId, eventId: request.id, value: .string(allow ? "allowed-once" : "rejected"))
    }

    /// Answer one batch of questions.
    public func answerQuestion(_ request: QuestionRequest, answers: [String: QuestionAnswer]) async throws {
        let payload = request.items.map { item -> JSONValue in
            let answer = answers[item.id]
            return .object(dropping: [
                "id": .string(item.id),
                "selected": .array((answer?.selected ?? []).map(JSONValue.string)),
                "custom": answer?.custom.map(JSONValue.string),
            ])
        }
        if DshLog.interrupts {
            let detail = request.items.map { item in
                let picked = (answers[item.id]?.selected ?? []).joined(separator: "|")
                let custom = answers[item.id]?.custom.map { " 自填=\($0)" } ?? ""
                return "\(item.id)=\(picked)\(custom)"
            }.joined(separator: " ; ")
            Diagnostics.shared.log(.info, "提问", "提交 题数=\(request.items.count) \(detail)")
        }
        try await answer(clientId: request.clientId, eventId: request.id, value: .object(["answers": .array(payload)]))
    }

    private func answer(clientId: String, eventId: String, value: JSONValue) async throws {
        try await transport.call("$events/result", .object([
            "clientId": .string(clientId),
            "eventId": .string(eventId),
            "outcome": .object(["kind": .string("result"), "value": value]),
        ]))
    }
}

/// One way this machine can behave when a conversation starts.
public struct AgentPreset: Identifiable, Equatable, Sendable {
    public let id: String
    /// Display name, in whatever language the machine speaks.
    public let name: String
    public let detail: String
    /// What a conversation gets when nobody chooses.
    public let isDefault: Bool
}

/// The session a subagent's conversation belongs to, and how it was spawned:
/// `one-shot`, `continuable`, or `unknown` when only the list has said.
public struct SubagentParent: Equatable, Sendable {
    public var id: String
    public var mode: String
}

/// A session's passive live state from dsh's `session/state`.
public struct SessionLiveState: Equatable, Sendable {
    public let active: Bool
    public let running: Bool
}

/// One plugin mounted in the machine's dsh.
public struct PluginEntry: Identifiable, Equatable, Sendable {
    public let id: String
    /// Package name, the most recognisable thing about it.
    public let module: String
    public let enabled: Bool
    /// Lifecycle state when enabled — `active`, `pending`, or absent.
    public let phase: String?
}

/// What to do with a message the agent has not claimed yet.
public enum QueueAction: Equatable, Sendable {
    case edit(String)
    case remove
    case steer

    var kind: String {
        switch self {
        case .edit: return "edit"
        case .remove: return "remove"
        case .steer: return "steer"
        }
    }
}

/// One conversation the search matched, and where.
public struct SearchHit: Identifiable, Equatable, Sendable {
    public var id: String
    public var snippet: String
}

/// An image being sent with a prompt.
public struct PromptImage: Sendable, Equatable {
    public var mediaType: String
    public var base64: String
    public var name: String?

    public init(mediaType: String, base64: String, name: String?) {
        self.mediaType = mediaType
        self.base64 = base64
        self.name = name
    }
}

/// What the person picked for one question.
public struct QuestionAnswer: Equatable {
    public var selected: [String]
    public var custom: String?

    public init(selected: [String] = [], custom: String? = nil) {
        self.selected = selected
        self.custom = custom
    }
}

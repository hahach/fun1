/// One session's transcript, folded from its event log.
///
/// The harness never sends a rendered view. It sends the same append-only event
/// log it persists, and every client folds it into whatever it wants to show.
/// That is what lets this app render a conversation started in the web UI: the
/// fold is a pure function of the events.
///
/// dsh delivers it through `session/follow` (docs/dsh-0.2-protocol.md §4):
/// a snapshot of the tail, then every event after it, in order. A follow cannot
/// resume from a position, so every reconnect brings a new snapshot, and the
/// snapshot replaces what was held — `adopt(snapshot:)`.
///
/// Three rules the fold depends on:
///
/// - **Events are numbered and ordered.** `seq` dedupes, so an older page that
///   overlaps what is held cannot double-render a message.
/// - **The model's output streams outside the log.** `assistant-stream` frames
///   build a bubble token by token and are never persisted; the
///   `assistant/message` that follows replaces the bubble with the assembled
///   content. An attempt dsh abandons leaves nothing in the log, so its bubble
///   is taken down — `receiveStream(_:)`.
/// - **Tool cards are drawn here.** dsh attaches no rendering hints to a
///   tool call; the card is chosen from the tool's name and arguments.

import Foundation

@MainActor
@Observable
public final class Conversation {
    public let sessionId: String

    /// The transcript, in log order.
    public private(set) var items: [ConversationItem] = []
    /// True between `turn/start` and `turn/end`.
    public private(set) var running = false
    public private(set) var title: String?
    public private(set) var todos: [TodoItem] = []
    /// Messages sent but not yet claimed by the agent.
    public private(set) var queue: [QueuedMessage] = []
    /// Fraction of the context window in use, when the machine reports it.
    public private(set) var contextFraction: Double?
    /// Tokens in the window and its size, kept alongside the fraction because
    /// "83%" and "830k of 1M" answer different questions.
    public private(set) var contextTokens: Int?
    public private(set) var contextWindow: Int?
    /// Turns, steps, and timings. Nil until the first turn has run.
    public private(set) var stats: SessionStats?
    /// Tokens in and out, and how much of the input was cached.
    public private(set) var tokens: TokenUsage?
    /// Where the context has gone: system prompt, tool schemas, conversation.
    public private(set) var contextBreakdown: ContextBreakdown?
    /// How much the agent may touch, and what else it could be set to.
    public private(set) var permissions: PermissionChoice?
    /// Skills this session offers, from `skills/list`. Fetched once; skills do
    /// not appear mid-sentence, and a request per keystroke would.
    public var skills: [SlashCommand] = []
    /// Whether `skills` is the machine's answer rather than the empty default.
    public var skillsKnown = false
    /// Commands the *machine* will run for this session, from `commands/list`.
    ///
    /// Kept apart from the skills because sending them is a different act: a
    /// skill is text the model reads, a command is handed to `commands/execute`.
    /// `machineLine(for:)` is the whole of that decision.
    public var machineCommands: [SlashCommand] = []
    /// Whether `machineCommands` is the machine's answer. Until it is, a slash
    /// line cannot be routed as a command — so it is fetched again on reconnect.
    public var commandsKnown = false

    /// Everything the composer offers after a slash, commands first.
    ///
    /// Commands first because they are the ones with a right answer — a skill
    /// name is a word the model may or may not know, while `/permission` with no
    /// argument prints what it is currently set to.
    public var slashCommands: [SlashCommand] { machineCommands + skills }

    /// The command line to run on the machine, when `text` names one.
    ///
    /// Only a name the machine listed counts, and `machineCommand(in:among:)` is
    /// where that is decided — the composer asks the same question before it
    /// sends. Everything else that starts with a slash — a path, a sentence, a
    /// skill — has to keep going to the model as a message, which is what the app
    /// did before commands were routable and what a stray `/tmp is full` still
    /// needs. An older dsh that lists no commands therefore routes nothing, and
    /// loses nothing.
    public func machineLine(for text: String) -> String? {
        guard machineCommand(in: text, among: machineCommands) != nil else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Children this session spawned, and whether the machine could say.
    public var subagents: [SubagentChild] = []
    public var subagentsKnown = false
    /// Set when a `subagent/descriptor` event lands, so the list is refetched
    /// rather than going stale the moment the agent spawns something.
    public private(set) var subagentsStale = false
    /// Whether the session is in plan mode, which changes what the composer says.
    public private(set) var planning = false
    /// The session's working directory, learned from the summary.
    public var cwd: String?
    /// The model in use, for the header.
    public private(set) var modelName: String?
    /// The provider of `modelName`, when the log or a projection says.
    public private(set) var modelProvider: String?
    /// The `subagent` projection's lifecycle mode; nil for ordinary sessions.
    public private(set) var subagentMode: SubagentChild.Mode?

    /// True while the first snapshot, or an older page, is on its way.
    public var loading = false
    /// True when older pages exist.
    public private(set) var hasMore = false
    /// Lowest event sequence held, the cursor for loading older pages.
    public private(set) var oldestSeq: Int?
    /// Highest event sequence held: the snapshot's cursor, then every event
    /// folded after it. An older page is read through this, so it comes from
    /// the same log the window does.
    public private(set) var cursor: Int?
    /// True once a snapshot has landed, so the view can tell empty from unloaded.
    public private(set) var loaded = false
    /// Bumped whenever the window is replaced. An older page asked for before
    /// that must not land after it: it was read against a window that is gone.
    public private(set) var generation = 0

    /// 行表水位：`items` 或 `running` 每变一次就自增。视图侧凭它判断上次折出来的行还能不能复用。
    public private(set) var revision = 0
    /// 收到的流式分片数，与真正写回 `items` 的次数。合并省了多少次重算，日志里看得见。
    public private(set) var streamedFrames = 0
    public private(set) var streamedFlushes = 0
    /// 手在拖的时候不写回 `items`，抬起后一次性写回；暂停期间增量仍进 `streamBuffer`，不丢字。
    /// 手指按住不动（dragging 为真但无位移）也暂停，这是接受的取舍：抬起即恢复。由会话页按手势开关。
    public var streamingPaused = false

    /// The attempt the model is streaming now, from its `start` frame: which
    /// bubble its chunks belong to.
    private var streaming: (attemptId: String, turn: Int, step: Int)?

    /// 尚未写回的流式增量，按 `turn.step` 分别缓冲 text 与 reasoning。
    /// 逐片改 `items` 等于逐片重算整页；60 ms 并成一次，最终文本与逐片应用一字不差。
    /// 用数组而不是字典：同一窗里跨步的几片按到达顺序写回，气泡次序才不变。
    private var streamBuffer: [(key: String, turn: Int, step: Int, text: String, reasoning: String, at: Date)] = []
    /// 排队中的合并窗任务。只判「有没有」，取消即置 nil，同一个窗不会排两次。
    private var flushTask: Task<Void, Never>?
    /// 合并窗：60 ms。
    private static let streamWindow: UInt64 = 60_000_000

    /// Streaming bubbles by `turn.step`.
    private var assistantIndex: [String: Int] = [:]
    /// Tool cards by call id.
    private var toolIndex: [String: Int] = [:]
    /// Event sequences already folded.
    private var seen: Set<Int> = []
    /// 每个已折 seq 的事件类型。合并快照时用它确认重叠区还是同一份日志：
    /// myAILab 的合成 seq 按位置重排，完成的那一步会把同一个 seq 从 turn/start
    /// 换成 assistant/message；这时不能只折“更新的”事件，得整窗换掉。
    private var foldedTypes: [Int: String] = [:]
    /// Command lines that have started and not yet finished, by the machine's
    /// command id — the join between `command/run` and `command/done`.
    private var runningCommands: [String: String] = [:]
    /// Projection watermarks, so an out-of-order projection frame cannot go backwards.
    private var projectionSeq: [String: Int] = [:]
    /// Optimistic bubbles, by the `requestId` they were sent under, holding the
    /// text they were shown with and the photos, still in hand, sent beside it.
    ///
    /// The harness mints its own id for a message, but logs the sender's
    /// `requestId` on it as `source.rpcId` — that is the join. Without it the
    /// optimistic copy stays on screen and every message appears twice.
    private var pending: [(id: String, text: String, images: [ImageAttachment])] = []
    /// Queue entries shown before the machine listed them, by `requestId`.
    /// Kept across `inbox` updates until the machine's own entry, or the
    /// message itself, says where it went.
    private var provisional: [QueuedMessage] = []

    public init(sessionId: String, title: String? = nil, cwd: String? = nil) {
        self.sessionId = sessionId
        self.title = title
        self.cwd = cwd
    }

    // MARK: - History

    /// Replace everything with a snapshot from `session/follow`.
    ///
    /// Swapped in whole rather than merged, as dsh's own client does: the
    /// snapshot is the tail of the log as of its `cursor`, and every event after
    /// it follows on the same stream. Older pages loaded before are dropped, and
    /// scrolling back fetches them again. What this device sent and the machine
    /// has not logged yet survives the swap — that message is still on its way.
    public func adopt(snapshot: JSONValue) {
        generation += 1
        // 快照整份替换窗口：上一份的忙态不属于它。dsh 的 turn/start 会在下面折叠时
        // 重新置真；myAILab 的快照不重放已完成轮次的 turn/start，不清就会一直忙。
        running = false
        // 缓冲里的增量属于即将被换掉的窗口：先写回再清空，排队的 flush 也一并取消。
        flushStream()
        items = []
        revision += 1
        assistantIndex = [:]
        toolIndex = [:]
        seen = []
        foldedTypes = [:]
        runningCommands = [:]
        // Projection watermarks are kept: `session/control` is a separate
        // stream, and a value it delivered after this snapshot was taken must
        // not be put back by the snapshot's older one.
        streaming = nil
        oldestSeq = nil
        cursor = nil
        let records = snapshot["records"]?.arrayValue ?? []
        for record in records {
            guard let event = record["event"] else { continue }
            apply(event: event)
        }
        oldestSeq = records.first?["event"]?["seq"]?.intValue
        cursor = snapshot["cursor"]?.intValue ?? cursor
        hasMore = snapshot["hasMore"]?.boolValue ?? false
        if let projections = snapshot["projections"] {
            absorbProjections(projections)
        }
        if let attempt = snapshot.path("assistantStream", "activeAttempt") {
            resume(attempt)
        }
        // Whatever the log did not confirm goes back where it was: at the end.
        for entry in pending {
            append(.user(UserTurn(id: entry.id, text: entry.text, images: entry.images, synthetic: false, at: Date(), rpcId: entry.id)))
        }
        loaded = true
    }

    /// 这份快照能不能并进已经持有的窗口，而不是整窗换掉。
    ///
    /// 能并的条件：窗口不为空（有 cursor 与最旧 seq），快照的最旧记录仍和窗口重叠
    /// （`snapshotOldest <= cursor`），快照的 cursor 不早于窗口已折到的位置，且重叠区的
    /// 每一条仍是最初折进去的同一个事件（按 seq 记下的类型没变）。
    /// 孤儿 tool/result 不落卡、会从 `seen` 摘掉，但仍记在 `foldedTypes` 里：重叠判据只看
    /// 后者，否则尾部带一条孤儿 tool/result 的快照会永远整窗换掉。
    /// 最后两条隔开 dsh 与 myAILab：dsh 的日志按追加稳定编号；myAILab 每次重建快照都按位置
    /// 重新编号，一步生成完会把同一个 seq 从 turn/start 换成 assistant/message——那时只能整窗换；
    /// live 的 turn/start（非活跃时）、turn/end、assistant/attempt 不进历史快照，跑过一轮后
    /// 快照 cursor 会小于窗口 cursor，也走整窗 adopt（已知口径，设计评审 §7.7）。
    public func canReconcile(snapshot: JSONValue) -> Bool {
        let records = snapshot["records"]?.arrayValue ?? []
        guard let heldCursor = cursor, oldestSeq != nil,
              let snapshotOldest = records.first?["event"]?["seq"]?.intValue,
              snapshotOldest <= heldCursor,
              let snapshotCursor = snapshot["cursor"]?.intValue, snapshotCursor >= heldCursor
        else { return false }
        for record in records {
            guard let event = record["event"], let seq = event["seq"]?.intValue, seq <= heldCursor else { continue }
            guard let type = event["type"]?.stringValue, foldedTypes[seq] == type else { return false }
        }
        return true
    }

    /// 新快照与持有的窗口有重叠时只把更新的记录折进去：已加载的旧页留着，不从头再来。
    ///
    /// 能并时（见 `canReconcile`）不换 items／seen／oldestSeq／hasMore，不清 `running`——
    /// 旧窗口里的 turn/start 不在新快照的 records 里，忙态由更新的记录与之后的事件推进。
    /// pending 也不重放：已有的乐观气泡还在 items 里。并进去返回 true；空窗口或接不上就照旧
    /// `adopt(snapshot:)` 整窗换掉并返回 false。
    @discardableResult
    public func reconcile(snapshot: JSONValue) -> Bool {
        guard canReconcile(snapshot: snapshot) else {
            adopt(snapshot: snapshot)
            return false
        }
        let records = snapshot["records"]?.arrayValue ?? []
        let heldCursor = cursor ?? 0
        // 换代：旧窗口之前发起的翻页不能再落进来。内容没有整窗换掉，其余都保留。
        generation += 1
        // 缓冲里的增量属于旧流；写回后由快照的 activeAttempt（若有）定现在的流。
        flushStream()
        streaming = nil
        for record in records {
            guard let event = record["event"], let seq = event["seq"]?.intValue, seq > heldCursor else { continue }
            apply(event: event)
        }
        if let snapshotCursor = snapshot["cursor"]?.intValue {
            cursor = max(cursor ?? snapshotCursor, snapshotCursor)
        }
        if let projections = snapshot["projections"] {
            absorbProjections(projections)
        }
        if let attempt = snapshot.path("assistantStream", "activeAttempt") {
            resetStreamingBubble(for: attempt)
            resume(attempt)
        }
        loaded = true
        return true
    }

    /// 续上的 attempt 会把它到现在为止的整段输出再折一遍：先清掉窗口里同一步已有的气泡正文，
    /// 否则旧正文叠在快照的流前缀上会翻倍。
    private func resetStreamingBubble(for attempt: JSONValue) {
        let turn = attempt["turn"]?.intValue ?? 0
        let step = attempt["step"]?.intValue ?? 0
        guard let index = assistantIndex["\(turn).\(step)"], index < items.count,
              case .assistant(var bubble) = items[index] else { return }
        bubble.text = ""
        bubble.reasoning = ""
        bubble.complete = false
        bubble.settledAt = nil
        items[index] = .assistant(bubble)
        revision += 1
    }

    /// 采纳 `SnapshotCache` 里那份缓存快照：上一次看到的画面，不是机器此刻的话。
    ///
    /// 缓存是某一次快照原样存下来的 JSON，忙态是从**存盘那一刻**的日志尾部折出来的：
    /// 存盘时若正跑着，尾部就是那一轮的 `turn/start`，结束它的 `turn/end` 发生在存盘
    /// 之后、文件里根本没有。折出来的 `running` 于是永远为真，直到下一次存盘。
    /// 所以缓存这一路不认忙态：清掉，也不把任何东西留成「进行中」，等活快照说话。
    /// 快照尾部可能没有 `turn/start`（claimedRunning=false）却带着 `activeAttempt`
    /// 尚未结束的气泡或运行中的工具卡，因此收尾必须无条件做。
    ///
    /// - Returns: 缓存快照是否声称有轮次在跑。只给诊断日志用。
    @discardableResult
    public func adoptCached(snapshot: JSONValue) -> Bool {
        adopt(snapshot: snapshot)
        let claimedRunning = running
        running = false
        streaming = nil
        // 存盘时还在流的气泡、还没收的工具卡同样没有下文：留着就是「进行中」的假象。
        completeStreaming()
        revision += 1
        return claimedRunning
    }

    /// Fold an older page from `session/events` in front of what is held.
    public func absorb(page: JSONValue) {
        let records = page["records"]?.arrayValue ?? []
        // Folded into a scratch conversation and spliced, which keeps the fold
        // itself append-only — the only order it is correct in.
        let older = Conversation(sessionId: sessionId)
        for record in records {
            guard let event = record["event"] else { continue }
            older.apply(event: event)
        }
        let held = Set(items.map(\.id))
        items.insert(contentsOf: older.items.filter { !held.contains($0.id) }, at: 0)
        revision += 1
        reindex()
        seen.formUnion(older.seen)
        // 旧页的事件类型也要记下：之后的快照重叠检查会用到（canReconcile）。
        foldedTypes.merge(older.foldedTypes) { _, new in new }
        if let first = records.first?["event"]?["seq"]?.intValue {
            oldestSeq = min(oldestSeq ?? first, first)
        }
        hasMore = page["hasMore"]?.boolValue ?? false
    }

    /// Show a title this device just set, until the machine's own projection
    /// says otherwise. Not through `applyProjection`: a watermark raised for a
    /// local guess would outrank every later rename made on the Mac.
    public func retitle(_ title: String) {
        self.title = title
    }

    /// Apply a projection block: a snapshot's, or a `session/projections`
    /// response.
    public func absorbProjections(_ block: JSONValue) {
        let asOf = block["asOfSeq"]?.intValue ?? 0
        for (key, value) in block["values"]?.objectValue ?? [:] {
            applyProjection(key: key, value: value, seq: asOf)
        }
    }

    // MARK: - Streaming

    /// Fold one `assistant-stream` frame (docs/dsh-0.2-protocol.md §4.2).
    ///
    /// `start` names the bubble, `chunk` grows it, `end` settles it. The
    /// persisted `assistant/message` arrives before `end` and has already
    /// replaced the bubble's text by then; an `abandoned` attempt has no such
    /// message, and what it streamed is taken down.
    public func receiveStream(_ frame: JSONValue) {
        switch frame["type"]?.stringValue {
        case "start":
            guard let id = frame["attemptId"]?.stringValue else { return }
            streaming = (id, frame["turn"]?.intValue ?? 0, frame["step"]?.intValue ?? 0)
        case "chunk":
            guard let attempt = streaming, frame["attemptId"]?.stringValue == attempt.attemptId,
                  let chunk = frame["chunk"] else { return }
            applyChunk(chunk, turn: attempt.turn, step: attempt.step, at: Conversation.date(frame["time"]))
        case "end":
            guard let attempt = streaming, frame["attemptId"]?.stringValue == attempt.attemptId else { return }
            // 收尾这一拍先写回：committed 的最后一片不能丢，abandoned 的缓冲要跟着气泡一起消失。
            flushStream()
            streaming = nil
            if frame.path("outcome", "kind")?.stringValue == "abandoned" {
                dropStreamed(turn: attempt.turn, step: attempt.step)
            }
        default:
            break
        }
    }

    /// Pick up an attempt that was already streaming when the snapshot was
    /// taken: its output so far, in the log's compact form, then the frames
    /// that follow on the stream.
    private func resume(_ attempt: JSONValue) {
        guard let id = attempt["attemptId"]?.stringValue else { return }
        let turn = attempt["turn"]?.intValue ?? 0
        let step = attempt["step"]?.intValue ?? 0
        streaming = (id, turn, step)
        for record in attempt["stream"]?.arrayValue ?? [] {
            let text = (record["texts"]?.arrayValue ?? []).compactMap(\.stringValue).joined()
            let at = Conversation.date(record["time0"] ?? record["time"])
            switch record["type"]?.stringValue {
            case "text-chunks" where !text.isEmpty:
                mutateAssistant(turn: turn, step: step, at: at) { $0.text += text }
            case "reasoning-chunks" where !text.isEmpty:
                mutateAssistant(turn: turn, step: step, at: at) { $0.reasoning += text }
            case "chunk":
                if let chunk = record["chunk"] { applyChunk(chunk, turn: turn, step: step, at: at) }
            default:
                break
            }
        }
    }

    /// Take down a bubble whose text the log will never hold.
    private func dropStreamed(turn: Int, step: Int) {
        // 缓冲里若还压着这一步的增量，先写回再摘：否则气泡消失之后它还会被重新长出来。
        flushStream()
        guard let index = assistantIndex["\(turn).\(step)"], case .assistant(let bubble) = items[index],
              !bubble.complete else { return }
        items.remove(at: index)
        revision += 1
        reindex()
    }

    static func date(_ milliseconds: JSONValue?) -> Date {
        guard let value = milliseconds?.doubleValue else { return Date() }
        return Date(timeIntervalSince1970: value / 1000)
    }

    /// Apply one projection change from a block above (`session/projections` or
    /// a snapshot's projections).
    public func applyProjection(key: String, value: JSONValue, seq: Int) {
        // Higher sequence wins. Frames can overtake the history baseline on a
        // reconnect, and a stale one must not undo a newer value.
        if let held = projectionSeq[key], held > seq { return }
        projectionSeq[key] = seq
        switch key {
        case "title":
            title = value.stringValue
        case "modelSelection":
            // 下一条消息的选择优先，其次是上一轮实际用的（与 Harness.models 同口径）。
            // myAILab 的会话模型变更经此到达；dsh 同形，也让标签与勾选跟上。
            for selected in [value["next"], value["lastUsed"]] {
                if let model = selected?["model"]?.stringValue, !model.isEmpty {
                    modelName = model
                    modelProvider = selected?["provider"]?.stringValue
                    break
                }
            }
        case "todos":
            todos = (value.arrayValue ?? []).compactMap { item in
                guard let content = item["content"]?.stringValue,
                      let status = TodoItem.Status(rawValue: item["status"]?.stringValue ?? "") else { return nil }
                return TodoItem(content: content, status: status)
            }
        case "contextPressure":
            let window = value["contextWindow"]?.doubleValue
            let used = value["projectedTokens"]?.doubleValue ?? value["pressureTokens"]?.doubleValue
            if let window, window > 0, let used {
                contextFraction = min(1, used / window)
            } else {
                contextFraction = nil
            }
            contextTokens = value["projectedTokens"]?.intValue ?? value["pressureTokens"]?.intValue
            contextWindow = value["contextWindow"]?.intValue
        case "plan":
            planning = value["mode"]?.stringValue == "plan" || value["active"]?.boolValue == true
        // The four below were already arriving and being discarded. Folding them
        // is a `case` each; the alternative was a request per number.
        case "sessionStats":
            stats = SessionStats(value)
        case "tokenUsage":
            tokens = TokenUsage(value)
        case "contextBreakdown":
            contextBreakdown = ContextBreakdown(value)
        case "permissions":
            permissions = PermissionChoice(value)
        case "subagent":
            subagentMode = value["mode"]?.stringValue.flatMap { SubagentChild.Mode(rawValue: $0) }
        case "inbox":
            applyInbox(value)
        default:
            break
        }
    }

    /// Take the refetch flag, so a caller cannot loop on it.
    public func consumeSubagentsStale() -> Bool {
        defer { subagentsStale = false }
        return subagentsStale
    }

    // MARK: - Events

    /// Fold one session event.
    public func apply(event: JSONValue) {
        guard let type = event["type"]?.stringValue else { return }
        let seq = event["seq"]?.intValue ?? 0
        guard seen.insert(seq).inserted else { return }
        foldedTypes[seq] = type
        cursor = max(cursor ?? seq, seq)
        let at = Conversation.date(event["time"])
        let data = event["data"] ?? .emptyObject

        // 人类 transcript 的持久来源是 append-origin 事件；surfaceOp 为 replace 的
        // 事件只替换模型可见面（compaction 检查点即如此），Web 客户端同样不把它
        // 当普通消息显示，也不删除被它 shadow 的旧可见条目。
        if Conversation.isReplacementSurface(event) { return }
        if type == "user/message", data.path("source", "kind")?.stringValue == "compact-checkpoint" { return }

        switch type {
        case "turn/start":
            running = true
            // 忙态参与行表的 settled 判据（turnEndIds），所以也算一次行表变化。
            revision += 1
        case "turn/end":
            running = false
            revision += 1
            completeStreaming(at: at)
            if let reason = data["reason"]?["kind"]?.stringValue, reason != "success", reason != "completed" {
                let detail = data.path("reason", "error", "message")?.stringValue
                    ?? data.path("reason", "message")?.stringValue
                    ?? data.path("reason", "failure", "message")?.stringValue
                if let detail, !detail.isEmpty {
                    append(.notice(Notice(id: "n\(seq)", kind: .failure, text: detail, at: at)))
                }
            }
        case "command/run":
            // Remembered rather than drawn: `command/done` follows within the
            // round trip and is the half with something to say. The pairing is
            // what makes that half readable — the done event carries an id and
            // an outcome, not the words that produced them.
            if let id = data["commandId"]?.stringValue {
                let name = data["name"]?.stringValue ?? ""
                let args = data["args"]?.stringValue ?? ""
                runningCommands[id] = "/\(name)\(args)"
            }
        case "command/done":
            let id = data["commandId"]?.stringValue ?? ""
            let line = runningCommands.removeValue(forKey: id)
            let said = data["text"]?.stringValue ?? ""
            // A command that was run from the browser, or from a log page
            // loaded after the fact, has no `command/run` here to pair with. The
            // outcome is still worth a line — it is the session's own record of
            // what happened — so it goes out on its own.
            let text = [line, said].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
            if !text.isEmpty {
                append(.notice(Notice(
                    id: "cmd-\(seq)",
                    kind: data["kind"]?.stringValue == "error" ? .failure : .info,
                    text: text,
                    at: at
                )))
            }
        case "user/message":
            appendUserMessage(data, seq: seq, at: at)
        case "assistant/message":
            finishAssistant(data, seq: seq, at: at)
        case "assistant/attempt":
            // An attempt that ended without a message — a failure, or one a
            // retry replaces. What it streamed is not the answer; the retry
            // streams into the same step.
            dropStreamed(turn: data["turn"]?.intValue ?? 0, step: data["step"]?.intValue ?? 0)
        case "session/title":
            if let named = data["title"]?.stringValue { title = named }
        case "tool/call":
            openToolCard(data, at: at)
        case "tool/result":
            // A result with no card to land on is not folded, so its sequence
            // is not spent either: were its call to arrive later, the result
            // re-delivered behind it has to be able to land.
            if !closeToolCard(data, at: at) { seen.remove(seq) }
        case "todo/write":
            todos = (data["todos"]?.arrayValue ?? []).compactMap { item in
                guard let content = item["content"]?.stringValue,
                      let status = TodoItem.Status(rawValue: item["status"]?.stringValue ?? "") else { return nil }
                return TodoItem(content: content, status: status)
            }
        case "subagent/descriptor":
            // The descriptor itself is the machine's business — it carries
            // model-hidden content and the fold has no use for it. What matters
            // here is only that the child list just changed.
            subagentsStale = true
        case "request/header":
            if let model = data.path("header", "config", "model")?.stringValue {
                modelName = model
                modelProvider = data.path("header", "config", "provider")?.stringValue
            }
        default:
            // Log-only events (`step/start`, `request/context`, `agent/inbox/spliced`
            // — the `inbox` projection says the same, whole)
            // and every event a plugin adds after this build shipped. Silence is
            // the documented default; a client that guessed would render noise.
            break
        }
    }

    private func appendUserMessage(_ message: JSONValue, seq: Int, at: Date) {
        let kind = message.path("source", "kind")?.stringValue ?? "user"
        // A tool result reaches the log as `tool/result`; if one shows up here it
        // is a duplicate of a card already on screen.
        if kind == "tool" { return }
        let blocks = message["content"]?.arrayValue ?? []
        let text = Conversation.plainText(blocks)
        let images: [ImageAttachment] = blocks.compactMap { block in
            guard block["type"]?.stringValue == "image", let ref = block["attachment"] else { return nil }
            guard let id = ref["attachmentId"]?.stringValue else { return nil }
            return ImageAttachment(
                id: id,
                mediaType: ref["mediaType"]?.stringValue ?? "image/png",
                base64: nil,
                bytes: ref["bytes"]?.intValue,
                width: ref["width"]?.intValue,
                height: ref["height"]?.intValue,
                name: ref["name"]?.stringValue
            )
        }
        if kind == "runtime-context" {
            // The machine's own note to the model about where it is running,
            // refreshed every turn. Nobody said it, and shown it would be a
            // page of boilerplate in front of every answer.
            return
        }
        if kind != "user" {
            // Injected context: a file-change notice, an AGENTS.md, a skill body.
            // It is real model input, so hiding it would misrepresent the
            // conversation, but it did not come from the person either.
            let summary = message.path("source", "summary")?.stringValue
            let id = message["id"]?.stringValue ?? "u\(seq)"
            append(.user(UserTurn(id: id, text: summary ?? text, images: images, synthetic: true, at: at)))
            return
        }
        if text.isEmpty && images.isEmpty { return }
        // The real copy of something this device sent: the `requestId` it went
        // under comes back as `source.rpcId`. Its optimistic bubble and its
        // provisional queue entry are retired here rather than by the `inbox`
        // update, which can be missed across a reconnect.
        var shown = images
        let rpcId = message.path("source", "rpcId")?.stringValue
        if let rpcId {
            shown = Conversation.carry(clearPending(rpcId), into: images)
            provisional.removeAll { $0.id == rpcId }
            queue.removeAll { $0.id == rpcId }
            // 同一 requestId 的真实 user 消息可能先由快照落到界面，随后实时流又补一次；
            // 已有同 rpcId 的真实条目时不再追加。
            if items.contains(where: { item in
                guard case .user(let turn) = item else { return false }
                return turn.rpcId == rpcId
            }) {
                return
            }
        }
        let id = message["id"]?.stringValue ?? "u\(seq)"
        append(.user(UserTurn(id: id, text: text, images: shown, synthetic: false, at: at, rpcId: rpcId)))
    }

    /// Remove the optimistic bubble sent under this `requestId`.
    /// - Returns: the photos it was showing, for the real copy to keep.
    @discardableResult
    private func clearPending(_ requestId: String) -> [ImageAttachment] {
        guard let index = pending.firstIndex(where: { $0.id == requestId }) else { return [] }
        let images = pending.remove(at: index).images
        items.removeAll { $0.id == requestId }
        revision += 1
        reindex()
        return images
    }

    /// The real copy's attachments, wearing the bytes this device already has.
    ///
    /// The machine names each photo by attachment id only, and fetching it back
    /// means the thumbnail blinks to a placeholder at the moment the message is
    /// confirmed — for a photo that never left the phone's memory. The machine
    /// keeps the order it was given, so the local copies pair up by position;
    /// when the counts disagree the pairing is a guess, and the real ids fetch
    /// as usual instead.
    static func carry(_ local: [ImageAttachment], into real: [ImageAttachment]) -> [ImageAttachment] {
        guard !local.isEmpty, local.count == real.count else { return real }
        return zip(real, local).map { real, local in
            ImageAttachment(
                id: real.id,
                mediaType: real.mediaType,
                base64: real.base64 ?? local.base64,
                bytes: real.bytes,
                width: real.width,
                height: real.height,
                name: real.name
            )
        }
    }

    /// 收一片增量：只入缓冲，不碰 `items`——每次改 `items` 都是一次整页重算。
    private func applyChunk(_ chunk: JSONValue, turn: Int, step: Int, at: Date) {
        guard let kind = chunk["type"]?.stringValue else { return }
        switch kind {
        case "text-delta":
            guard let text = chunk["text"]?.stringValue, !text.isEmpty else { return }
            buffer(text: text, reasoning: nil, turn: turn, step: step, at: at)
        case "reasoning-delta":
            guard let text = chunk["text"]?.stringValue, !text.isEmpty else { return }
            buffer(text: nil, reasoning: text, turn: turn, step: step, at: at)
        default:
            // `tool-call-delta` is covered by the `tool/call` event that follows,
            // and `usage`/`finish`/`block-*` carry nothing to render.
            break
        }
    }

    /// 入缓冲，并排一次 60 ms 之后的写回。
    private func buffer(text: String?, reasoning: String?, turn: Int, step: Int, at: Date) {
        streamedFrames += 1
        let key = "\(turn).\(step)"
        if let index = streamBuffer.firstIndex(where: { $0.key == key }) {
            if let text { streamBuffer[index].text += text }
            if let reasoning { streamBuffer[index].reasoning += reasoning }
        } else {
            // 时刻取这一串里的第一片：气泡的 `at` 与逐片应用时是同一个值。
            streamBuffer.append((key: key, turn: turn, step: step, text: text ?? "", reasoning: reasoning ?? "", at: at))
        }
        // 气泡当场占位（正文仍留在缓冲里）：同一轮里正文后面常紧跟工具卡，
        // 等 60 ms 再建就会排到工具卡后面，次序与逐片应用不一致。
        ensureAssistant(turn: turn, step: step, at: at)
        scheduleFlush()
    }

    /// 建出这一步的气泡占位。正文与思考由 flush 一次性写进去。
    private func ensureAssistant(turn: Int, step: Int, at: Date) {
        let key = "\(turn).\(step)"
        guard assistantIndex[key] == nil else { return }
        assistantIndex[key] = items.count
        items.append(.assistant(AssistantTurn(
            id: "a\(key)", turn: turn, step: step, text: "", reasoning: "", complete: false, at: at
        )))
        revision += 1
    }

    /// 排一次合并窗。已经在队里的不再排——一个窗只有一个任务。
    private func scheduleFlush() {
        guard !streamingPaused else { return }
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.streamWindow)
            guard !Task.isCancelled else { return }
            self?.flushStream()
        }
    }

    /// 把缓冲一次性写回 `items`，并取消排队中的 flush。
    ///
    /// 所有会结束或替换窗口的时点（`end`、`assistant/message`、`adopt`、`dropStreamed`、
    /// 轮末收尾）都先调它：最后一片留在缓冲里等一个已被取消的任务，就是丢字。
    public func flushStream() {
        flushTask?.cancel()
        flushTask = nil
        guard !streamBuffer.isEmpty else { return }
        let pending = streamBuffer
        streamBuffer = []
        streamedFlushes += 1
        for entry in pending {
            mutateAssistant(turn: entry.turn, step: entry.step, at: entry.at) { turn in
                turn.text += entry.text
                turn.reasoning += entry.reasoning
            }
        }
    }

    private func finishAssistant(_ data: JSONValue, seq: Int, at: Date) {
        // 最终文本要整体覆盖气泡：缓冲里的尾巴先按原顺序落进去，再覆盖。
        flushStream()
        let turn = data["turn"]?.intValue ?? 0
        let step = data["step"]?.intValue ?? 0
        let blocks = data.path("message", "content")?.arrayValue ?? []
        let text = Conversation.plainText(blocks)
        let reasoning = Conversation.joined(blocks, ofType: "reasoning")
        let key = "\(turn).\(step)"
        if text.isEmpty && reasoning.isEmpty {
            // A step that only called tools. The tool cards carry it; an empty
            // bubble above them would just be a gap.
            if let index = assistantIndex.removeValue(forKey: key) {
                items.remove(at: index)
                revision += 1
                reindex()
            }
            return
        }
        mutateAssistant(turn: turn, step: step, at: at) {
            $0.text = text
            $0.reasoning = reasoning
            $0.complete = true
            $0.settledAt = at
        }
    }

    private func mutateAssistant(turn: Int, step: Int, at: Date, _ change: (inout AssistantTurn) -> Void) {
        let key = "\(turn).\(step)"
        if let index = assistantIndex[key], case .assistant(var turnItem) = items[index] {
            change(&turnItem)
            items[index] = .assistant(turnItem)
            revision += 1
            return
        }
        var fresh = AssistantTurn(id: "a\(key)", turn: turn, step: step, text: "", reasoning: "", complete: false, at: at)
        change(&fresh)
        assistantIndex[key] = items.count
        items.append(.assistant(fresh))
        revision += 1
    }

    private func openToolCard(_ data: JSONValue, at: Date) {
        guard let callId = data["callId"]?.stringValue else { return }
        let name = data["name"]?.stringValue ?? "tool"
        let arguments = data["arguments"]?.stringValue ?? "{}"
        let presentation = Conversation.questionPresentation(name: name, arguments: arguments)
            ?? Conversation.callPresentation(name: name, arguments: arguments)
        let card = ToolCard(
            id: callId,
            name: name,
            arguments: arguments,
            presentation: presentation,
            resultText: nil,
            failed: false,
            running: true,
            at: at
        )
        if let index = toolIndex[callId] {
            items[index] = .tool(card)
            revision += 1
            return
        }
        toolIndex[callId] = items.count
        items.append(.tool(card))
        revision += 1
    }

    @discardableResult
    private func closeToolCard(_ data: JSONValue, at: Date) -> Bool {
        let message = data["message"] ?? .emptyObject
        let callId = message.path("source", "callId")?.stringValue ?? message["toolCallId"]?.stringValue
        guard let callId, let index = toolIndex[callId], case .tool(var card) = items[index] else { return false }
        card.running = false
        card.finishedAt = at
        card.failed = data["error"] != nil && data["error"]?.isNull == false
            || message["isError"]?.boolValue == true
        card.resultText = Conversation.plainText(message["content"]?.arrayValue ?? [])
        if case .question(let questions, _) = card.presentation {
            card.presentation = .question(items: questions, answers: card.failed ? nil : Conversation.answers(in: card.resultText))
        } else {
            card.presentation = Conversation.resultPresentation(card.resultText, current: card.presentation)
        }
        items[index] = .tool(card)
        revision += 1
        return true
    }

    /// Mark any still-streaming bubble finished. A turn can end without a final
    /// message — cancellation, a provider error — and a bubble left with its
    /// caret blinking would claim the answer is still coming. `at` is that
    /// end's own time, which is all the moment such a bubble ever gets.
    private func completeStreaming(at: Date? = nil) {
        // 标记完成之前先写回：完成之后才到的增量会让已收尾的气泡再长一截。
        flushStream()
        for index in assistantIndex.values {
            guard index < items.count, case .assistant(var turnItem) = items[index], !turnItem.complete else { continue }
            turnItem.complete = true
            turnItem.settledAt = at
            items[index] = .assistant(turnItem)
            revision += 1
        }
        for index in toolIndex.values {
            guard index < items.count, case .tool(var card) = items[index], card.running else { continue }
            card.running = false
            items[index] = .tool(card)
            revision += 1
        }
    }

    private func append(_ item: ConversationItem) {
        items.append(item)
        revision += 1
    }

    /// replace 的 `surfaceOp` 是对象（`{op:'replace', startSeq, endSeq}`）或非
    /// `append` 的字符串；旧日志缺省该字段时仍按 append 折叠，保持兼容。
    private static func isReplacementSurface(_ event: JSONValue) -> Bool {
        guard let op = event["surfaceOp"], !op.isNull else { return false }
        return op.stringValue != "append"
    }

    /// Rebuild the index maps after an insert or a removal shifted positions.
    private func reindex() {
        assistantIndex = [:]
        toolIndex = [:]
        for (index, item) in items.enumerated() {
            switch item {
            case .assistant(let turnItem): assistantIndex["\(turnItem.turn).\(turnItem.step)"] = index
            case .tool(let card): toolIndex[card.id] = index
            default: break
            }
        }
    }

    // MARK: - Side channels

    /// Apply the `inbox` projection: messages sent and not yet claimed, those
    /// waiting for the next turn and those to be cut into the running one. The
    /// whole set arrives every time, so this replaces rather than merges —
    /// except for what this device sent and the machine has not listed yet.
    func applyInbox(_ value: JSONValue) {
        var listed: [QueuedMessage] = []
        var requestIds: Set<String> = []
        for (target, placement) in [("next-step", "steering"), ("next-turn", "queued")] {
            for message in value[target]?.arrayValue ?? [] {
                guard let id = message["id"]?.stringValue else { continue }
                // The machine stages its own input in the inbox too — a question
                // answer (`user-question-reply`) waiting for the step boundary, a
                // goal's next round (`goal`). None of it was typed to be sent, so
                // none of it belongs in the queue strip.
                guard message.path("source", "kind")?.stringValue == "user" else { continue }
                if let requestId = message.path("source", "rpcId")?.stringValue { requestIds.insert(requestId) }
                let text = Conversation.plainText(message["content"]?.arrayValue ?? [])
                listed.append(QueuedMessage(id: id, text: text, placement: placement))
            }
        }
        // 窗口内的本地删除/改文优先：投影晚一拍时不要把陈旧内容画回来。
        let now = Date()
        droppedQueueIDs = droppedQueueIDs.filter { now.timeIntervalSince($0.value) < Self.queueGrace }
        editedQueueText = editedQueueText.filter { now.timeIntervalSince($0.value.at) < Self.queueGrace }
        if !droppedQueueIDs.isEmpty {
            listed.removeAll { droppedQueueIDs[$0.id] != nil }
        }
        if !editedQueueText.isEmpty {
            listed = listed.map { item in
                guard let edit = editedQueueText[item.id] else { return item }
                if edit.text == item.text { editedQueueText[item.id] = nil; return item }
                var updated = item
                updated.text = edit.text
                return updated
            }
        }
        provisional.removeAll { requestIds.contains($0.id) }
        // 排队确认：撤掉同 requestId 的乐观气泡——正文等轮次收走后以真实事件重现。
        for requestId in requestIds where isPending(id: requestId) {
            dropPending(id: requestId)
        }
        queue = listed + provisional
    }

    /// State the model without waiting for a turn.
    ///
    /// The fold learns the model from `request/header`, which only exists once
    /// something has run. A session that has never run still has a model, and
    /// showing it is what lets someone notice it is the wrong one before they
    /// spend a turn finding out.
    public func setModel(_ name: String?) {
        guard let name, !name.isEmpty else { return }
        modelName = name
    }

    public func setRunning(_ value: Bool) {
        running = value
        revision += 1
        if !value { completeStreaming() }
    }

    /// Fold DSH's live `session/state` answer into the busy state.
    ///
    /// A follow snapshot only carries the tail of the log, so a long turn's
    /// `turn/start` can be cut off and `running` stays false. `running` true is
    /// authoritative and makes the page busy at once. `running` false clears a
    /// stale fold, but not this page's optimistic send while its prompt RPC is
    /// still in flight: the server may not have started the turn yet.
    ///
    /// - Parameters:
    ///   - running: whether DSH says a turn is running.
    ///   - localBusy: this page's optimistic `runningNow`.
    ///   - sendInFlight: whether a prompt RPC from this page is still in flight.
    /// - Returns: the optimistic busy value to keep.
    @discardableResult
    public func reconcileLiveRunning(_ running: Bool, localBusy: Bool, sendInFlight: Bool) -> Bool {
        if running {
            if !self.running { setRunning(true) }
            return localBusy
        }
        if self.running { setRunning(false) }
        return localBusy && sendInFlight
    }

    /// The assistant bubbles a finished turn ends on: the last one of its turn
    /// (a later bubble names a different turn), settled, and — for the newest
    /// turn — only once the fold has seen the turn end. These are the places a
    /// turn's finish time belongs.
    public func turnEndIds() -> Set<String> {
        var ids: Set<String> = []
        var last: AssistantTurn?
        for item in items {
            guard case .assistant(let turn) = item else { continue }
            if let previous = last, previous.turn != turn.turn, previous.complete {
                ids.insert(previous.id)
            }
            last = turn
        }
        if let newest = last, newest.complete, !running {
            ids.insert(newest.id)
        }
        return ids
    }

    /// Show a message in the queue strip before the machine has listed it,
    /// under the `requestId` it is sent with. The machine's own entry replaces
    /// it the moment `inbox` names that request — same shape as `showPending`,
    /// aimed at the other place.
    public func showQueued(text: String, id: String) {
        let entry = QueuedMessage(id: id, text: text.trimmingCharacters(in: .whitespacesAndNewlines), placement: "queued")
        provisional.append(entry)
        queue.append(entry)
    }

    /// Take back a provisional queue entry whose send failed. A no-op when the
    /// machine has already listed it, which is the correct outcome: the
    /// machine's word beats the guess.
    public func dropQueued(id: String) {
        provisional.removeAll { $0.id == id }
        queue.removeAll { $0.id == id }
        // 删除请求已受理，但投影可能还没反映：记一笔墓碑，别让陈旧列表把它画回来。
        droppedQueueIDs[id] = Date()
    }

    /// 刚删掉的条目标记（id → 时刻）。投影晚一拍时按它过滤，超过窗口自动失效。
    private var droppedQueueIDs: [String: Date] = [:]
    /// 刚改过文本的条目（id → 文本与时刻）。陈旧投影回来时用本地文本覆盖。
    private var editedQueueText: [String: (text: String, at: Date)] = [:]
    /// 乐观窗口：窗口内以本地为准；超过就承认服务端（删除没成功时条目会回来，这是事实）。
    private static let queueGrace: TimeInterval = 15

    /// Whether the machine has listed this queue entry. Until it has, the
    /// entry has no id the machine knows, so it cannot be steered or taken
    /// back yet.
    public func isListed(_ item: QueuedMessage) -> Bool {
        !provisional.contains { $0.id == item.id }
    }

    /// Show an entry as steering into the running turn, or as queued again,
    /// before the machine's `inbox` says so — which it does, and wins.
    public func setPlacement(_ placement: String, of id: String) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].placement = placement
    }

    /// Show a message optimistically, before the machine has logged it, under
    /// the `requestId` it is sent with. The real `user/message` names that
    /// request and replaces it.
    ///
    /// Photos show at once from the bytes being sent. Uploading them is the slow
    /// part of a send, and a bubble that showed the words but not the photos for
    /// those seconds read as the photos having been dropped.
    public func showPending(text: String, id: String, images: [PromptImage] = []) {
        let local = images.enumerated().map { index, image in
            ImageAttachment(id: "\(id)#\(index)", mediaType: image.mediaType, base64: image.base64)
        }
        pending.append((id: id, text: text.trimmingCharacters(in: .whitespacesAndNewlines), images: local))
        append(.user(UserTurn(id: id, text: text, images: local, synthetic: false, at: Date(), rpcId: id)))
    }

    /// Whether an optimistic message is still waiting for the machine's copy.
    public func isPending(id: String) -> Bool {
        pending.contains { $0.id == id }
    }

    /// Whether a provisional queue entry is still the one on screen.
    public func isQueued(id: String) -> Bool {
        queue.contains { $0.id == id }
    }

    /// 本地先把条目标成"已插话"：服务端确认前界面就能给出反馈。
    public func markSteering(id: String) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].placement = "steering"
    }

    /// 编辑成功：本地先改文本，界面不必等下一拍投影。
    public func updateQueuedText(id: String, text: String) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].text = text
        editedQueueText[id] = (text, Date())
    }

    /// 插话被拒：放回排队态，等下一次投影刷新对齐。
    public func markQueued(id: String) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].placement = "queued"
    }

    /// Drop an optimistic message whose send failed.
    public func dropPending(id: String) {
        pending.removeAll { $0.id == id }
        items.removeAll { $0.id == id }
        revision += 1
        reindex()
    }

    public func note(_ text: String, kind: Notice.Kind = .warning) {
        append(.notice(Notice(id: "note-\(items.count)-\(text.hashValue)", kind: kind, text: text, at: Date())))
    }
}

// MARK: - View parsing

extension Conversation {
    /// Concatenate the text blocks of a content array.
    static func plainText(_ blocks: [JSONValue]) -> String {
        joined(blocks, ofType: "text")
    }

    static func joined(_ blocks: [JSONValue], ofType type: String) -> String {
        blocks
            .filter { $0["type"]?.stringValue == type }
            .compactMap { $0["text"]?.stringValue }
            .joined()
    }

    /// `ask_user_question` as a question card, from the questions in its
    /// arguments. Nil — and so the generic card — unless every one of them can
    /// be read: a card that shows the raw call beats one that shows nothing,
    /// and beats one that silently leaves a question out.
    static func questionPresentation(name: String, arguments: String) -> ToolPresentation? {
        guard name == "ask_user_question",
              let questions = (try? JSONValue(data: Data(arguments.utf8)))?["questions"]?.arrayValue,
              !questions.isEmpty
        else { return nil }
        let items = questions.compactMap(QuestionItem.init(json:))
        return items.count == questions.count ? .question(items: items, answers: nil) : nil
    }

    /// The person's answers, from the result text dsh logs for the tool:
    /// `{"answers":[{"id":…,"selected":[…],"custom":…}]}` — the same shape
    /// `Harness.answerQuestion` sends. Nil when it is not that.
    static func answers(in text: String?) -> [String: QuestionAnswer]? {
        guard let text, let list = (try? JSONValue(data: Data(text.utf8)))?["answers"]?.arrayValue else { return nil }
        var answers: [String: QuestionAnswer] = [:]
        for entry in list {
            guard let id = entry["id"]?.stringValue else { continue }
            answers[id] = QuestionAnswer(
                selected: (entry["selected"]?.arrayValue ?? []).compactMap(\.stringValue),
                custom: entry["custom"]?.stringValue
            )
        }
        return answers
    }

    /// Choose a card for a tool call from its name and arguments.
    ///
    /// dsh sends no render hints (docs/dsh-0.2-protocol.md §8.2), so the
    /// tools worth a dedicated card are named here — the shell, the two file
    /// writers, the two searches. Everything else, including whatever a plugin
    /// adds, gets the generic card with its most telling argument.
    static func callPresentation(name: String, arguments: String) -> ToolPresentation {
        let input = (try? JSONValue(data: Data(arguments.utf8))) ?? .emptyObject
        let path = input["file_path"]?.stringValue
        switch name {
        case "bash":
            return .terminal(
                command: input["command"]?.stringValue ?? name,
                cwd: input["workdir"]?.stringValue,
                output: nil,
                exitCode: nil
            )
        case "edit" where path != nil:
            return .diff(title: path ?? name, files: [FileDiff(
                path: path ?? name,
                oldText: input["old_string"]?.stringValue,
                newText: input["new_string"]?.stringValue ?? ""
            )])
        case "write" where path != nil:
            return .diff(title: path ?? name, files: [FileDiff(path: path ?? name, oldText: nil, newText: input["content"]?.stringValue ?? "")])
        case "grep", "glob":
            return .search(title: input["pattern"]?.stringValue ?? name, lines: [], truncated: false, total: 0)
        case "read", "read_image":
            return .generic(title: path ?? name, kind: "read", detail: nil)
        case "web_fetch":
            return .generic(title: input["url"]?.stringValue ?? name, kind: "fetch", detail: nil)
        case "web_search":
            let queries = (input["queries"]?.arrayValue ?? []).compactMap(\.stringValue)
            return .generic(title: queries.first ?? name, kind: "search", detail: queries.count > 1 ? queries.joined(separator: "\n") : nil)
        default:
            let salient = ["description", "file_path", "path", "pattern", "url", "name"].lazy
                .compactMap { input[$0]?.stringValue }.first { !$0.isEmpty }
            return .generic(title: name, kind: nil, detail: salient)
        }
    }

    /// Fill in a card from its tool's result text: the shell's exit code, the
    /// lines a search found. Other cards show the text as it is.
    static func resultPresentation(_ text: String?, current: ToolPresentation) -> ToolPresentation {
        guard let text else { return current }
        switch current {
        case .terminal(let command, let cwd, let output, _):
            return .terminal(command: command, cwd: cwd, output: output, exitCode: exitCode(in: text))
        case .search(let title, _, _, _):
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            return .search(title: title, lines: lines, truncated: false, total: lines.count)
        default:
            return current
        }
    }

    /// The `[exit code: N]` marker dsh's shell tool ends its result with.
    static func exitCode(in text: String) -> Int? {
        guard let range = text.range(of: #"\[exit code: (-?\d+)\]"#, options: [.regularExpression, .backwards]) else { return nil }
        return Int(text[range].dropFirst("[exit code: ".count).dropLast())
    }
}

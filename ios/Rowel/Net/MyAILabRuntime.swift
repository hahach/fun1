import Foundation
import DshClientCore

/// 会话内自造 seq：单调递增、每条事件唯一（D2 §1.3）。
final class MyAILabSeq: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(start: Int = 0) { value = start }

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value += 1
        return current
    }

    func ensureAtLeast(_ n: Int) {
        lock.lock()
        if value < n { value = n }
        lock.unlock()
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 一轮 SSE 消费的结果：会话事件／流帧、提问 waterfall、需要取消的提问。
struct MyAILabTurnOutput {
    var items: [JSONValue] = []
    var question: JSONValue? = nil
    var cancels: [String] = []
    var done = false
}

/// 把 myAILab 的 SSE 事件映射成 dsh 事件与 assistant-stream 帧。
/// 同一个实例只由一个后台任务顺序消费；文本／思考累积在实例里。
final class MyAILabTurnEmitter {
    let mid: Int
    let sessionId: String
    let turn: Int
    let step: Int
    let attemptId: String
    let startedAfterSeq: Int
    /// 是否在新轮次第一次出现正文前发 assistant-stream start 帧。
    /// 不能叫 `announceStart`：那会和方法 `announceStart()` 重名。
    let announcesStart: Bool

    private let seq: MyAILabSeq
    private let now: () -> Double
    private(set) var text: String
    private(set) var reasoning: String
    private(set) var done = false
    private(set) var finalModel: String?
    private(set) var finalProviderId: String?
    var lastError: String? { errorMessage }
    /// 已收到终态提示（state=incomplete/failed/timeout）或 error 帧；
    /// 这种中断要按终态收尾，不能当网络掉线继续续流。
    var hasTerminalSignal: Bool { terminalState != nil }

    /// 已收到的终态提示；nil 表示没有。流在 done 前结束时可据此核对服务端快照。
    var terminalOutcome: (state: String, message: String?)? {
        guard let terminalState else { return nil }
        return (terminalState, terminalMessage)
    }

    private var revision = 0
    private var chunkIndex = 0
    private var started = false
    private var announcedStart = false
    private var errorMessage: String?
    private var terminalState: String?
    private var terminalMessage: String?
    private var toolArguments: [String: String] = [:]
    private var pendingQuestions: Set<String> = []

    init(mid: Int,
         sessionId: String,
         turn: Int,
         step: Int,
         attemptId: String,
         startedAfterSeq: Int,
         seq: MyAILabSeq,
         announceStart: Bool,
         initialText: String = "",
         initialReasoning: String = "",
         now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.mid = mid
        self.sessionId = sessionId
        self.turn = turn
        self.step = step
        self.attemptId = attemptId
        self.startedAfterSeq = startedAfterSeq
        self.announcesStart = announceStart
        self.seq = seq
        self.text = initialText
        self.reasoning = initialReasoning
        self.now = now
    }

    /// 发 assistant-stream start 帧（提示用的新轮）；续流轮不调用。
    func announceStart() -> [JSONValue] {
        guard !announcedStart else { return [] }
        announcedStart = true
        started = true
        revision += 1
        return [.object([
            "type": .string("assistant-stream"),
            "frame": .object([
                "type": .string("start"),
                "attemptId": .string(attemptId),
                "revision": .number(Double(revision)),
                "turn": .number(Double(turn)),
                "step": .number(Double(step)),
                "startedAfterSeq": .number(Double(startedAfterSeq))
            ])
        ])]
    }

    func consume(frame: SSEFrame) -> MyAILabTurnOutput {
        var output = MyAILabTurnOutput()
        guard !done else { return output }
        guard let data = Self.frameData(frame) else { return output }
        let type = data["type"]?.stringValue ?? frame.event ?? ""
        switch type {
        case "delta":
            guard let content = data["content"]?.stringValue, !content.isEmpty else { break }
            ensureStarted(&output)
            text += content
            output.items.append(chunkFrame(kind: "text-delta", blockIndex: 0, text: content))
        case "reasoning":
            guard let content = data["content"]?.stringValue, !content.isEmpty else { break }
            ensureStarted(&output)
            reasoning += content
            output.items.append(chunkFrame(kind: "reasoning-delta", blockIndex: 1, text: content))
        case "tool_call":
            guard let callId = data["call_id"]?.stringValue else { break }
            let name = data["name"]?.stringValue ?? "tool"
            let arguments = data["arguments"]?.stringValue ?? "null"
            toolArguments[callId] = arguments
            output.items.append(MyAILabSemantics.eventItem(
                type: "tool/call",
                seq: seq.next(),
                time: now(),
                data: .object([
                    "callId": .string(callId),
                    "name": .string(name),
                    "arguments": .string(arguments)
                ])
            ))
        case "tool_result":
            guard let callId = data["call_id"]?.stringValue else { break }
            let rawOutput = data["output"]?.stringValue ?? ""
            let truncated = data["truncated"]?.boolValue ?? false
            let textOut = rawOutput + (truncated ? MyAILabSemantics.truncatedSuffix(output: rawOutput) : "")
            output.items.append(MyAILabSemantics.eventItem(
                type: "tool/result",
                seq: seq.next(),
                time: now(),
                data: .object([
                    "message": .object([
                        "source": .object(["callId": .string(callId)]),
                        "content": .array([
                            .object(["type": .string("text"), "text": .string(textOut)])
                        ])
                    ])
                ])
            ))
            if pendingQuestions.remove(callId) != nil { output.cancels.append(callId) }
        case "question":
            guard let callId = data["call_id"]?.stringValue,
                  let arguments = toolArguments[callId],
                  let waterfall = MyAILabSemantics.questionWaterfall(
                      conversationId: sessionId,
                      callId: callId,
                      arguments: arguments
                  ) else { break }
            pendingQuestions.insert(callId)
            output.question = waterfall
        case "status":
            // 终态提示帧（state=incomplete/failed/timeout）不一定跟着 done 到达；
            // 收到它就把等待中的提问卡收掉，若流随后关闭由 finishWithoutDone 落终态。
            if let state = data["state"]?.stringValue, !state.isEmpty {
                terminalState = state
                terminalMessage = data["text"]?.stringValue
                cancelPendingQuestions(into: &output)
            }
        case "error":
            if let message = data["message"]?.stringValue, !message.isEmpty { errorMessage = message }
            if terminalState == nil { terminalState = "failed" }
            if terminalMessage == nil { terminalMessage = data["message"]?.stringValue }
            cancelPendingQuestions(into: &output)
        case "done":
            finish(done: data, into: &output)
        default:
            break
        }
        return output
    }

    /// 流在 `done` 之前关闭：有终态提示时按终态收尾并保留已生成正文；
    /// 否则收掉流式气泡并落 failed。
    func finishWithoutDone(message: String) -> MyAILabTurnOutput {
        var output = MyAILabTurnOutput()
        guard !done else { return output }
        if let state = terminalState {
            // 终态提示帧已经说明了结果，只是 done 没来：按终态收尾并保留已生成正文。
            let mapped = state == "failed" ? "error" : state
            finish(done: .object([
                "status": .string(mapped),
                "message_id": .number(Double(mid))
            ]), into: &output)
            return output
        }
        done = true
        if started || announcedStart || !text.isEmpty || !reasoning.isEmpty {
            output.items.append(MyAILabSemantics.eventItem(
                type: "assistant/attempt",
                seq: seq.next(),
                time: now(),
                data: .object([
                    "turn": .number(Double(turn)),
                    "step": .number(Double(step))
                ])
            ))
            revision += 1
            output.items.append(.object([
                "type": .string("assistant-stream"),
                "frame": .object([
                    "type": .string("end"),
                    "attemptId": .string(attemptId),
                    "revision": .number(Double(revision)),
                    "index": .number(Double(chunkIndex)),
                    "outcome": .object(["kind": .string("abandoned")])
                ])
            ]))
        }
        let reason: JSONValue = .object([
            "kind": .string("failed"),
            "error": .object(["message": .string(message)])
        ])
        output.items.append(MyAILabSemantics.eventItem(
            type: "turn/end",
            seq: seq.next(),
            time: now(),
            data: .object([
                "turn": .number(Double(turn)),
                "reason": reason
            ])
        ))
        cancelPendingQuestions(into: &output)
        output.done = true
        return output
    }

    private func cancelPendingQuestions(into output: inout MyAILabTurnOutput) {
        guard !pendingQuestions.isEmpty else { return }
        output.cancels.append(contentsOf: pendingQuestions.sorted())
        pendingQuestions.removeAll()
    }

    private func ensureStarted(_ output: inout MyAILabTurnOutput) {
        if !started, announcesStart { output.items.append(contentsOf: announceStart()) }
    }

    private func chunkFrame(kind: String, blockIndex: Int, text: String) -> JSONValue {
        revision += 1
        let index = chunkIndex
        chunkIndex += 1
        return .object([
            "type": .string("assistant-stream"),
            "frame": .object([
                "type": .string("chunk"),
                "attemptId": .string(attemptId),
                "revision": .number(Double(revision)),
                "index": .number(Double(index)),
                "time": .number(now()),
                "chunk": .object([
                    "type": .string(kind),
                    "index": .number(Double(blockIndex)),
                    "text": .string(text)
                ])
            ])
        ])
    }

    private func finish(done data: JSONValue, into output: inout MyAILabTurnOutput) {
        done = true
        let status = data["status"]?.stringValue
            ?? terminalState.map { $0 == "failed" ? "error" : $0 }
            ?? "done"
        let finalMid = data["message_id"]?.intValue ?? mid
        finalModel = data["model"]?.stringValue
        finalProviderId = data["provider_id"]?.stringValue
        let content = MyAILabSemantics.assistantContentBlocks(text: text, reasoning: reasoning)
        var assistantSeq: Int? = nil
        if !content.isEmpty {
            let messageSeq = seq.next()
            assistantSeq = messageSeq
            var eventData: [String: JSONValue] = [
                "turn": .number(Double(turn)),
                "step": .number(Double(step)),
                "message": .object([
                    "id": .string("m\(finalMid)"),
                    "role": .string("assistant"),
                    "content": .array(content)
                ])
            ]
            if let usage = MyAILabSemantics.mapUsage(data["usage"]) { eventData["usage"] = usage }
            output.items.append(MyAILabSemantics.eventItem(
                type: "assistant/message",
                seq: messageSeq,
                time: now(),
                data: .object(eventData)
            ))
            if let model = data["model"]?.stringValue, !model.isEmpty {
                output.items.append(MyAILabSemantics.eventItem(
                    type: "request/header",
                    seq: seq.next(),
                    time: now(),
                    data: .object([
                        "header": .object([
                            "config": .object(["model": .string(model)])
                        ])
                    ])
                ))
            }
        }
        revision += 1
        let outcome: JSONValue
        if let assistantSeq {
            outcome = .object([
                "kind": .string("committed"),
                "eventType": .string("assistant/message"),
                "seq": .number(Double(assistantSeq))
            ])
        } else {
            outcome = .object(["kind": .string("abandoned")])
        }
        output.items.append(.object([
            "type": .string("assistant-stream"),
            "frame": .object([
                "type": .string("end"),
                "attemptId": .string(attemptId),
                "revision": .number(Double(revision)),
                "index": .number(Double(chunkIndex)),
                "outcome": outcome
            ])
        ]))
        let reason = MyAILabSemantics.turnEndReason(
            status: status,
            errorMessage: errorMessage ?? terminalMessage
        )
        output.items.append(MyAILabSemantics.eventItem(
            type: "turn/end",
            seq: seq.next(),
            time: now(),
            data: .object([
                "turn": .number(Double(turn)),
                "reason": reason
            ])
        ))
        cancelPendingQuestions(into: &output)
        output.done = true
    }

    private static func frameData(_ frame: SSEFrame) -> JSONValue? {
        guard !frame.data.isEmpty, let value = try? JSONValue(data: Data(frame.data.utf8)) else { return nil }
        return value
    }
}

// MARK: - 订阅者与会话运行时

final class MyAILabSubscriber: @unchecked Sendable {
    let sid: String
    let continuation: AsyncThrowingStream<JSONValue, Error>.Continuation
    var attached = false
    var removed = false
    var buffer: [MyAILabBufferedItem] = []
    /// 订阅时刻捕获的活跃续流覆盖；对账时用来判断快照是否已包含实时正文。
    var overrides: [Int: MyAILabLiveOverride] = [:]

    init(sid: String, continuation: AsyncThrowingStream<JSONValue, Error>.Continuation) {
        self.sid = sid
        self.continuation = continuation
    }

    func finish() { continuation.finish() }
    func fail(_ error: Error) { continuation.finish(throwing: error) }
}

struct MyAILabSubscription: @unchecked Sendable {
    let subscriber: MyAILabSubscriber
    let stream: AsyncThrowingStream<JSONValue, Error>
    let overrides: [Int: MyAILabLiveOverride]
}

private struct MyAILabLiveState {
    var token: UUID
    var turn: Int
    var step: Int
    var attemptId: String
    var startedAfterSeq: Int
    var text: String
    var reasoning: String
}

/// 每会话事件总线：follow 订阅者共享同一份事件流；续流任务归运行时所有，
/// 短订阅者（refreshSnapshotCache）取消时不会取消续流任务。
final class MyAILabSessionRuntime: @unchecked Sendable {
    let sessionId: String
    let seq: MyAILabSeq

    private let lock = NSLock()
    private var subscribers: [MyAILabSubscriber] = []
    private var liveStates: [Int: MyAILabLiveState] = [:]
    private var tasks: [UUID: TaskEntry] = [:]
    private var midTokens: [Int: UUID] = [:]
    private var turnCount = 0
    private var midTurns: [Int: Int] = [:]
    private var lastAssistantMid: Int?
    private var knownMessageIds: Set<Int> = []
    private var loadedHistory = false
    private var attemptCounters: [Int: Int] = [:]
    private var rpcOverrides: [Int: String] = [:]

    private struct TaskEntry {
        let token: UUID
        var mid: Int?
        var task: Task<Void, Never>?
    }

    init(sessionId: String) {
        self.sessionId = sessionId
        self.seq = MyAILabSeq()
    }

    // MARK: - 订阅

    /// 注册一个 follow 订阅者：先缓冲，快照到达后再放行。
    /// 返回的 overrides 是注册时刻活跃续流任务的当前正文，供快照覆盖。
    func subscribe() -> MyAILabSubscription {
        var continuation: AsyncThrowingStream<JSONValue, Error>.Continuation!
        let stream = AsyncThrowingStream<JSONValue, Error>(bufferingPolicy: .unbounded) { continuation = $0 }
        let subscriber = MyAILabSubscriber(sid: UUID().uuidString, continuation: continuation)
        continuation.onTermination = { [weak self, weak subscriber] _ in
            guard let subscriber else { return }
            self?.remove(subscriber)
        }
        lock.lock()
        subscribers.append(subscriber)
        let overrides = liveOverridesLocked()
        subscriber.overrides = overrides
        lock.unlock()
        return MyAILabSubscription(subscriber: subscriber, stream: stream, overrides: overrides)
    }

    /// 不带活跃 live state 的总线发布（续流启动失败时落 turn/end failed 用）。
    func publishStandalone(_ items: [JSONValue]) {
        guard !items.isEmpty else { return }
        lock.lock()
        for item in items {
            for subscriber in subscribers {
                if subscriber.attached {
                    subscriber.continuation.yield(item)
                } else {
                    subscriber.buffer.append(MyAILabBufferedItem(item: item, mid: nil))
                }
            }
        }
        lock.unlock()
    }

    func attach(subscriber: MyAILabSubscriber, snapshot: JSONValue) {
        attach(subscriber: subscriber, snapshot: snapshot, meta: nil)
    }

    func attach(subscriber: MyAILabSubscriber, snapshot: JSONValue, meta: MyAILabSnapshotResult?) {
        lock.lock()
        guard !subscriber.removed, !subscriber.attached else {
            lock.unlock()
            return
        }
        subscriber.attached = true
        let buffered = subscriber.buffer
        subscriber.buffer.removeAll()
        let items: [JSONValue]
        let finalSnapshot: JSONValue
        if let meta {
            let reconciled = MyAILabSemantics.reconcileBuffered(
                buffered,
                snapshot: meta,
                overrides: subscriber.overrides
            )
            seq.ensureAtLeast(reconciled.nextSeq)
            items = reconciled.items
            finalSnapshot = reconciled.snapshot
        } else {
            items = buffered.map(\.item)
            finalSnapshot = snapshot
        }
        subscriber.continuation.yield(finalSnapshot)
        for item in items { subscriber.continuation.yield(item) }
        lock.unlock()
    }

    func fail(subscriber: MyAILabSubscriber, error: Error) {
        lock.lock()
        subscriber.removed = true
        subscribers.removeAll { $0 === subscriber }
        lock.unlock()
        subscriber.fail(error)
    }

    private func remove(_ subscriber: MyAILabSubscriber) {
        lock.lock()
        subscriber.removed = true
        subscribers.removeAll { $0 === subscriber }
        lock.unlock()
    }

    // MARK: - 发布与实时状态

    func beginLiveState(mid: Int, token: UUID, turn: Int, step: Int, attemptId: String,
                        startedAfterSeq: Int, text: String, reasoning: String) {
        lock.lock()
        liveStates[mid] = MyAILabLiveState(
            token: token,
            turn: turn,
            step: step,
            attemptId: attemptId,
            startedAfterSeq: startedAfterSeq,
            text: text,
            reasoning: reasoning
        )
        lock.unlock()
    }

    func endLiveState(mid: Int, token: UUID) {
        lock.lock()
        if liveStates[mid]?.token == token { liveStates[mid] = nil }
        lock.unlock()
    }

    /// 发布一批会话总线项，并同步该 mid 的实时正文。已被替换的任务（token 不符）直接丢弃。
    func publish(mid: Int, token: UUID, items: [JSONValue], liveText: String, liveReasoning: String) {
        lock.lock()
        guard var state = liveStates[mid], state.token == token else {
            lock.unlock()
            return
        }
        state.text = liveText
        state.reasoning = liveReasoning
        liveStates[mid] = state
        if !items.isEmpty {
            for item in items {
                for subscriber in subscribers {
                    if subscriber.attached {
                        subscriber.continuation.yield(item)
                    } else {
                        subscriber.buffer.append(MyAILabBufferedItem(item: item, mid: mid))
                    }
                }
            }
        }
        lock.unlock()
    }

    /// 给已附着订阅者原子地换一份新快照（幂等 duplicate／重答后的刷新用）。
    func publishSnapshotAtomically(_ build: ([Int: MyAILabLiveOverride]) -> MyAILabSnapshotResult) -> MyAILabSnapshotResult {
        lock.lock()
        let result = build(liveOverridesLocked())
        // 先把 seq 抬到快照之后，再放快照，避免随后发布的事件落进快照的 seq 区间。
        seq.ensureAtLeast(result.nextSeq)
        for subscriber in subscribers where subscriber.attached {
            subscriber.continuation.yield(result.snapshot)
        }
        lock.unlock()
        return result
    }

    /// 记下 user 消息 id → 发送时的 requestId，后续快照据此回填 source.rpcId。
    func rememberRpcOverrides(_ overrides: [Int: String]) -> [Int: String] {
        lock.lock()
        for (id, rpc) in overrides { rpcOverrides[id] = rpc }
        let all = rpcOverrides
        lock.unlock()
        return all
    }

    func rpcOverridesSnapshot() -> [Int: String] {
        lock.lock()
        defer { lock.unlock() }
        return rpcOverrides
    }

    func currentLiveOverrides() -> [Int: MyAILabLiveOverride] {
        lock.lock()
        defer { lock.unlock() }
        return liveOverridesLocked()
    }

    private func liveOverridesLocked() -> [Int: MyAILabLiveOverride] {
        var result: [Int: MyAILabLiveOverride] = [:]
        for (mid, state) in liveStates {
            result[mid] = MyAILabLiveOverride(
                text: state.text,
                reasoning: state.reasoning,
                attemptId: state.attemptId,
                turn: state.turn,
                step: state.step,
                startedAfterSeq: state.startedAfterSeq
            )
        }
        return result
    }

    // MARK: - 历史元数据

    var hasHistory: Bool {
        lock.lock()
        defer { lock.unlock() }
        return loadedHistory
    }

    var latestAssistantMid: Int? {
        lock.lock()
        defer { lock.unlock() }
        return lastAssistantMid
    }

    /// 有已发出但还没拿到首个 status started（mid 未知）的 prompt。
    var hasPendingPrompt: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tasks.values.contains { $0.mid == nil }
    }

    var asOfSeq: Int { max(seq.current - 1, 0) }

    func applySnapshotMetadata(_ meta: MyAILabSnapshotResult) {
        lock.lock()
        turnCount = max(turnCount, meta.turnCount, meta.midTurns.values.max() ?? 0)
        for (mid, turn) in meta.midTurns { midTurns[mid] = turn }
        if let last = meta.lastAssistantMid {
            lastAssistantMid = max(lastAssistantMid ?? last, last)
        }
        knownMessageIds.formUnion(meta.messageIds)
        loadedHistory = true
        lock.unlock()
        seq.ensureAtLeast(meta.nextSeq)
    }

    func ingestHistory(_ messages: [JSONValue]) {
        var turn = 0
        var turns: [Int: Int] = [:]
        var last: Int? = nil
        var ids: Set<Int> = []
        for raw in messages {
            guard let role = raw["role"]?.stringValue else { continue }
            if let id = raw["id"]?.intValue { ids.insert(id) }
            if role == "user" { turn += 1 }
            if role == "assistant", let id = raw["id"]?.intValue {
                turns[id] = max(1, turn)
                last = id
            }
        }
        lock.lock()
        turnCount = max(turnCount, turn)
        for (id, value) in turns { midTurns[id] = value }
        if let last { lastAssistantMid = max(lastAssistantMid ?? last, last) }
        knownMessageIds.formUnion(ids)
        loadedHistory = true
        lock.unlock()
        seq.ensureAtLeast(messages.count)
    }

    /// 提示用：已有该 mid 的轮号就复用（重答），否则新开一轮。
    func turnForPrompt(mid: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if let existing = midTurns[mid] {
            lastAssistantMid = max(lastAssistantMid ?? mid, mid)
            return existing
        }
        turnCount += 1
        let turn = turnCount
        midTurns[mid] = turn
        lastAssistantMid = max(lastAssistantMid ?? mid, mid)
        return turn
    }

    func noteAttempt(mid: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let next = (attemptCounters[mid] ?? 0) + 1
        attemptCounters[mid] = next
        return next
    }

    func attemptNumbers() -> [Int: Int] {
        lock.lock()
        defer { lock.unlock() }
        return attemptCounters
    }

    // MARK: - 续流任务归属

    func reserveTask(token: UUID, mid: Int?) {
        lock.lock()
        if let mid, let existing = midTokens[mid], existing != token {
            let old = tasks.removeValue(forKey: existing)
            old?.task?.cancel()
        }
        tasks[token] = TaskEntry(token: token, mid: mid, task: nil)
        if let mid { midTokens[mid] = token }
        lock.unlock()
    }

    /// 仅当该 mid 还没有续流任务时占位（续流任务由运行时持有，多个订阅者只启动一次）。
    func reserveTaskIfAbsent(token: UUID, mid: Int) -> Bool {
        lock.lock()
        if let existing = midTokens[mid], tasks[existing] != nil {
            lock.unlock()
            return false
        }
        tasks[token] = TaskEntry(token: token, mid: mid, task: nil)
        midTokens[mid] = token
        lock.unlock()
        return true
    }

    func attachTask(token: UUID, task: Task<Void, Never>) {
        lock.lock()
        if var entry = tasks[token] {
            entry.task = task
            tasks[token] = entry
        }
        lock.unlock()
    }

    func associateTask(token: UUID, mid: Int) {
        lock.lock()
        guard var entry = tasks[token] else {
            lock.unlock()
            return
        }
        if let oldMid = entry.mid, midTokens[oldMid] == token { midTokens.removeValue(forKey: oldMid) }
        if let existing = midTokens[mid], existing != token {
            if let old = tasks.removeValue(forKey: existing) { old.task?.cancel() }
        }
        entry.mid = mid
        tasks[token] = entry
        midTokens[mid] = token
        lock.unlock()
    }

    func unregisterTask(token: UUID) {
        lock.lock()
        if let entry = tasks.removeValue(forKey: token) {
            if let mid = entry.mid, midTokens[mid] == token { midTokens.removeValue(forKey: mid) }
        }
        lock.unlock()
    }

    func hasStreamTask(mid: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let token = midTokens[mid] else { return false }
        return tasks[token] != nil
    }

    func cancelTask(mid: Int) {
        lock.lock()
        guard let token = midTokens.removeValue(forKey: mid) else {
            lock.unlock()
            return
        }
        let task = tasks[token]?.task
        lock.unlock()
        task?.cancel()
    }

    func cancelAllTasks() {
        lock.lock()
        let all = tasks.values.compactMap { $0.task }
        tasks.removeAll()
        midTokens.removeAll()
        lock.unlock()
        for task in all { task.cancel() }
    }

    func finishAll(error: Error) {
        lock.lock()
        let subs = subscribers
        subscribers.removeAll()
        for subscriber in subs { subscriber.removed = true }
        let taskList = tasks.values.compactMap { $0.task }
        tasks.removeAll()
        midTokens.removeAll()
        liveStates.removeAll()
        lock.unlock()
        for subscriber in subs { subscriber.fail(error) }
        for task in taskList { task.cancel() }
    }
}

/// 全连接共享的 `$events` 总线：ready 先入队，之后只广播提问 waterfall／cancel。
final class MyAILabEventBus: @unchecked Sendable {
    let clientId: String

    private let lock = NSLock()
    private var subscribers: [MyAILabSubscriber] = []
    private var closed = false

    init(clientId: String = UUID().uuidString) {
        self.clientId = clientId
    }

    func subscribe(ready: JSONValue) -> (MyAILabSubscriber, AsyncThrowingStream<JSONValue, Error>) {
        var continuation: AsyncThrowingStream<JSONValue, Error>.Continuation!
        let stream = AsyncThrowingStream<JSONValue, Error>(bufferingPolicy: .unbounded) { continuation = $0 }
        let subscriber = MyAILabSubscriber(sid: UUID().uuidString, continuation: continuation)
        subscriber.attached = true
        continuation.onTermination = { [weak self, weak subscriber] _ in
            guard let subscriber else { return }
            self?.remove(subscriber)
        }
        lock.lock()
        if closed {
            lock.unlock()
            subscriber.fail(CallError(code: "disconnected", message: "myAILab 连接已关闭"))
            return (subscriber, stream)
        }
        subscriber.continuation.yield(ready)
        subscribers.append(subscriber)
        lock.unlock()
        return (subscriber, stream)
    }

    func publish(_ item: JSONValue) {
        lock.lock()
        let current = subscribers
        lock.unlock()
        for subscriber in current { subscriber.continuation.yield(item) }
    }

    private func remove(_ subscriber: MyAILabSubscriber) {
        lock.lock()
        subscribers.removeAll { $0 === subscriber }
        lock.unlock()
    }

    func finishAll(error: Error) {
        lock.lock()
        closed = true
        let current = subscribers
        subscribers.removeAll()
        lock.unlock()
        for subscriber in current { subscriber.fail(error) }
    }

    /// 断网时断开当前订阅，但允许重连后重新 open（不置 closed）。
    func disconnectAll(error: Error) {
        lock.lock()
        let current = subscribers
        subscribers.removeAll()
        lock.unlock()
        for subscriber in current { subscriber.fail(error) }
    }
}

/// session/prompt 的首帧闸门：收到首个 `status started` 就放行，不等整条 SSE。
final class MyAILabStartedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int, Error>?
    private var result: Result<Int, Error>?
    private var finished = false

    func wait() async throws -> Int {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            lock.lock()
            if let result {
                self.result = nil
                finished = true
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            if finished {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func fulfill(_ result: Result<Int, Error>) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            finished = true
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        if !finished, self.result == nil { self.result = result }
        lock.unlock()
    }
}

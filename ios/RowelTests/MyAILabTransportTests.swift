import XCTest
import Foundation
@testable import Rowel

// MARK: - 测试辅助

private func messageRow(
    id: Int,
    role: String,
    content: String,
    reasoning: String? = nil,
    status: String = "done",
    streamOffset: Int? = nil,
    createdAt: String = "2026-10-27T12:00:00.000000+00:00",
    attachments: [JSONValue]? = nil
) -> JSONValue {
    var fields: [String: JSONValue] = [
        "id": .number(Double(id)),
        "role": .string(role),
        "content": .string(content),
        "status": .string(status),
        "created_at": .string(createdAt)
    ]
    if let reasoning { fields["reasoning"] = .string(reasoning) }
    if let streamOffset { fields["stream_offset"] = .number(Double(streamOffset)) }
    if let attachments { fields["attachments"] = .array(attachments) }
    return .object(fields)
}

private func attachmentRow(
    id: String,
    mime: String = "image/png",
    filename: String? = "scheduler-config.png",
    width: Int = 1024,
    height: Int = 768
) -> JSONValue {
    .object(dropping: [
        "id": .string(id),
        "mime": .string(mime),
        "filename": filename.map(JSONValue.string),
        "width": .number(Double(width)),
        "height": .number(Double(height))
    ])
}

private func sseFrame(_ value: JSONValue) -> MyAILabSSEFrame {
    MyAILabSemantics.sseFrame(value)
}

private func streamFrame(_ frame: JSONValue) -> JSONValue {
    .object(["type": .string("assistant-stream"), "frame": frame])
}

private func eventItems(_ items: [JSONValue]) -> [JSONValue] {
    items.compactMap { item in
        guard item["type"]?.stringValue == "event" else { return nil }
        return item["event"]
    }
}

private func makeEmitter(
    mid: Int = 107,
    sessionId: String = "c1",
    turn: Int = 1,
    step: Int = 1,
    attemptId: String? = nil,
    startedAfterSeq: Int = 0,
    seqStart: Int = 0,
    announceStart: Bool = true,
    initialText: String = "",
    initialReasoning: String = ""
) -> MyAILabTurnEmitter {
    MyAILabTurnEmitter(
        mid: mid,
        sessionId: sessionId,
        turn: turn,
        step: step,
        attemptId: attemptId ?? "m\(mid):1",
        startedAfterSeq: startedAfterSeq,
        seq: MyAILabSeq(start: seqStart),
        announceStart: announceStart,
        initialText: initialText,
        initialReasoning: initialReasoning,
        now: { 1_000 }
    )
}

private final class FakeMyAILabHTTP: MyAILabHTTP, @unchecked Sendable {
    var host: String { "fake:1" }

    private let lock = NSLock()
    private var responses: [String: JSONValue] = [:]
    private var jsonErrors: [String: Error] = [:]
    private var sseErrors: [String: Error] = [:]
    private var recorded: [(method: String, path: String, query: [URLQueryItem], body: JSONValue?)] = []
    private var answers: [(callId: String, body: JSONValue)] = []
    private var promptContinuation: AsyncThrowingStream<MyAILabSSEFrame, Error>.Continuation?
    private var resumeFrames: [MyAILabSSEFrame] = []
    private var promptStartFrames = true
    private var jsonCounts: [String: Int] = [:]
    private var jsonHoldCall: [String: Int] = [:]
    private var jsonWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func setResponse(_ path: String, _ value: JSONValue) {
        lock.lock()
        responses[path] = value
        lock.unlock()
    }

    func setError(_ path: String, _ error: Error) {
        lock.lock()
        jsonErrors[path] = error
        lock.unlock()
    }

    func setSSEError(_ method: String, _ path: String, _ error: Error) {
        lock.lock()
        sseErrors["\(method) \(path)"] = error
        lock.unlock()
    }

    func clearSSEError(_ method: String, _ path: String) {
        lock.lock()
        sseErrors.removeValue(forKey: "\(method) \(path)")
        lock.unlock()
    }

    func setResumeFrames(_ frames: [MyAILabSSEFrame]) {
        lock.lock()
        resumeFrames = frames
        lock.unlock()
    }

    func setPromptStartFrames(_ enabled: Bool) {
        lock.lock()
        promptStartFrames = enabled
        lock.unlock()
    }

    /// 让指定路径的第 `onCall` 次 JSON 调用挂起，直到 `releaseJSON`。
    func holdJSON(_ path: String, onCall: Int) {
        lock.lock()
        jsonHoldCall[path] = onCall
        lock.unlock()
    }

    func releaseJSON(_ path: String) {
        lock.lock()
        jsonHoldCall.removeValue(forKey: path)
        let waiters = jsonWaiters.removeValue(forKey: path) ?? []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    var requests: [(method: String, path: String, query: [URLQueryItem], body: JSONValue?)] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var hasPromptStream: Bool {
        lock.lock()
        defer { lock.unlock() }
        return promptContinuation != nil
    }

    var answerCalls: [(callId: String, body: JSONValue)] {
        lock.lock()
        defer { lock.unlock() }
        return answers
    }

    func connect() async throws {}

    func json(_ method: String, _ path: String, query: [URLQueryItem], body: JSONValue?) async throws -> JSONValue {
        lock.lock()
        recorded.append((method, path, query, body))
        jsonCounts[path, default: 0] += 1
        let callNumber = jsonCounts[path] ?? 0
        let hold = jsonHoldCall[path] == callNumber
        if let error = jsonErrors[path] {
            lock.unlock()
            throw error
        }
        let value = responses[path] ?? .emptyObject
        lock.unlock()
        if hold {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if jsonHoldCall[path] == callNumber {
                    jsonWaiters[path, default: []].append(continuation)
                    lock.unlock()
                } else {
                    lock.unlock()
                    continuation.resume()
                }
            }
        }
        return value
    }

    func sse(_ method: String, _ path: String, body: JSONValue?) async throws -> AsyncThrowingStream<MyAILabSSEFrame, Error> {
        let startFrames: Bool
        lock.lock()
        recorded.append((method, path, [], body))
        if let error = sseErrors["\(method) \(path)"] {
            lock.unlock()
            throw error
        }
        startFrames = promptStartFrames
        lock.unlock()
        if method == "POST", path == "/api/chat" {
            var continuation: AsyncThrowingStream<MyAILabSSEFrame, Error>.Continuation!
            let stream = AsyncThrowingStream<MyAILabSSEFrame, Error>(bufferingPolicy: .unbounded) { continuation = $0 }
            if startFrames {
                continuation.yield(sseFrame(.object([
                    "type": .string("status"),
                    "text": .string("准备中…")
                ])))
                continuation.yield(sseFrame(.object([
                    "type": .string("status"),
                    "text": .string("开始生成"),
                    "message_id": .number(107)
                ])))
            }
            lock.lock()
            promptContinuation = continuation
            lock.unlock()
            return stream
        }
        if method == "GET", path.hasPrefix("/api/chat/stream/") {
            var continuation: AsyncThrowingStream<MyAILabSSEFrame, Error>.Continuation!
            let stream = AsyncThrowingStream<MyAILabSSEFrame, Error>(bufferingPolicy: .unbounded) { continuation = $0 }
            lock.lock()
            let frames = resumeFrames
            lock.unlock()
            for frame in frames { continuation.yield(frame) }
            continuation.finish()
            return stream
        }
        var continuation: AsyncThrowingStream<MyAILabSSEFrame, Error>.Continuation!
        let stream = AsyncThrowingStream<MyAILabSSEFrame, Error>(bufferingPolicy: .unbounded) { continuation = $0 }
        continuation.finish()
        return stream
    }

    func upload(filename: String, mime: String, data: Data) async throws -> JSONValue {
        .object([
            "id": .string("att"),
            "mime": .string(mime),
            "byte_size": .number(Double(data.count))
        ])
    }

    func raw(_ path: String) async throws -> (data: Data, contentType: String?) {
        (Data([1, 2, 3]), "image/png")
    }

    func answer(callId: String, body: JSONValue) async throws -> JSONValue {
        lock.lock()
        answers.append((callId, body))
        lock.unlock()
        return .object(["ok": .bool(true)])
    }

    func finishPromptStream() {
        lock.lock()
        let continuation = promptContinuation
        promptContinuation = nil
        lock.unlock()
        continuation?.finish()
    }

    func sendPromptFrame(_ value: JSONValue) {
        lock.lock()
        let continuation = promptContinuation
        lock.unlock()
        continuation?.yield(sseFrame(value))
    }
}

// MARK: - 测试

final class MyAILabTransportTests: XCTestCase {
    // MARK: Core SSE

    func testSSEParserFramesEvents() throws {
        let text = """
        event: status
        data: {"type":"status","text":"started","message_id":107}

        event: delta
        data: {"type":"delta","content":"三处。"}

        """
        let frames = MyAILabSemantics.parseSSE(text)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].event, "status")
        let status = try JSONValue(data: Data(frames[0].data.utf8))
        XCTAssertEqual(status["text"]?.stringValue, "started")
        XCTAssertEqual(status["message_id"]?.intValue, 107)
        XCTAssertEqual(frames[1].event, "delta")
    }

    // MARK: 语义

    func testSessionListMapping() {
        let rows: JSONValue = .array([
            .object([
                "id": .string("c1"),
                "title": .string("归档脚本的三个坑"),
                "updated_at": .string("2026-10-27T12:40:19.900341+00:00"),
                "generating": .bool(true),
                "message_count": .number(4),
                "title_pending": .bool(true),
                "cwd": .string("/should-not-leak")
            ]),
            .object([
                "id": .string("c2"),
                "title": .null,
                "updated_at": .string("2026-10-26T02:13:58.410776+00:00"),
                "generating": .bool(false),
                "message_count": .number(0)
            ])
        ])
        let result = MyAILabSemantics.sessionList(rows)
        let first = result["items"]?[0]
        XCTAssertEqual(first?["sessionId"]?.stringValue, "c1")
        XCTAssertEqual(first?["running"]?.boolValue, true)
        XCTAssertEqual(first?["blank"]?.boolValue, false)
        XCTAssertEqual(first?["projections"]?["values"]?["title"]?.stringValue, "归档脚本的三个坑")
        XCTAssertEqual(first?["projections"]?["values"]?["titlePending"]?.boolValue, true)
        XCTAssertEqual(first?["updatedAt"]?.doubleValue ?? 0, 1793104819900.341, accuracy: 1)
        XCTAssertNil(first?["cwd"])
        XCTAssertNil(first?["projections"]?["values"]?["contextPressure"])
        XCTAssertNil(first?["projections"]?["values"]?["permissions"])
        let second = result["items"]?[1]
        XCTAssertEqual(second?["blank"]?.boolValue, true)
        XCTAssertNil(second?["projections"]?["values"]?["title"]?.stringValue)
    }

    func testSnapshotFourMessagesIsDeterministic() {
        let rows: [JSONValue] = [
            messageRow(id: 101, role: "user", content: "归档脚本为什么总是漏掉最后一天的对话？", createdAt: "2026-10-27T12:31:07.482119+00:00"),
            messageRow(id: 102, role: "assistant", content: "三处。第一处是日期边界。", reasoning: "先怀疑日期过滤的边界条件。", createdAt: "2026-10-27T12:31:42.901556+00:00"),
            messageRow(id: 103, role: "user", content: "第二处的调度时刻能改吗？", createdAt: "2026-10-27T12:35:02.117004+00:00", attachments: [attachmentRow(id: "att1")]),
            messageRow(id: 104, role: "assistant", content: "第三处的截图如下。", reasoning: "结合截图说明。", createdAt: "2026-10-27T12:36:10.223884+00:00")
        ]
        let options = MyAILabSnapshotOptions(maxMessages: 25, title: "归档脚本的三个坑")
        let first = MyAILabSemantics.snapshot(messages: rows, toolCalls: [], options: options)
        let second = MyAILabSemantics.snapshot(messages: rows, toolCalls: [], options: options)
        XCTAssertEqual(first.snapshot, second.snapshot)
        XCTAssertEqual(first.cursor, 3)
        XCTAssertEqual(first.nextSeq, 4)
        XCTAssertEqual(first.snapshot["records"]?.arrayValue?.count, 4)
        XCTAssertEqual(first.snapshot["hasMore"]?.boolValue, false)
        XCTAssertEqual(first.snapshot["projections"]?["values"]?["title"]?.stringValue, "归档脚本的三个坑")
        let seqs = first.snapshot["records"]?.arrayValue?.compactMap { $0.path("event", "seq")?.intValue } ?? []
        XCTAssertEqual(seqs, [0, 1, 2, 3])
        let assistant = first.snapshot["records"]?[1]?.path("event", "data", "message")
        XCTAssertEqual(assistant?["id"]?.stringValue, "m102")
        XCTAssertEqual(assistant?["content"]?[0]?["type"]?.stringValue, "reasoning")
        XCTAssertEqual(assistant?["content"]?[1]?["type"]?.stringValue, "text")
        let userWithImage = first.snapshot["records"]?[2]?.path("event", "data")
        XCTAssertEqual(userWithImage?["role"]?.stringValue, "user")
        XCTAssertEqual(userWithImage?["id"]?.stringValue, "m103")
        XCTAssertEqual(userWithImage?["turn"]?.intValue, 2)
        XCTAssertNil(userWithImage?["message"], "D2 §2.4 样本 1：data 即 user 消息本体，不再嵌套 message")
        XCTAssertEqual(userWithImage?["content"]?[1]?["type"]?.stringValue, "image")
        XCTAssertEqual(userWithImage?["content"]?[1]?["attachment"]?["attachmentId"]?.stringValue, "att1")
        XCTAssertEqual(userWithImage?["content"]?[1]?["attachment"]?["mediaType"]?.stringValue, "image/png")
        XCTAssertNil(first.generating)
    }


    @MainActor
    func testSnapshotUserMessageFoldsBeforeAssistant() {
        let rows: [JSONValue] = [
            messageRow(id: 1, role: "user", content: "我的问题"),
            messageRow(id: 2, role: "assistant", content: "回答")
        ]
        let meta = MyAILabSemantics.snapshot(
            messages: rows, toolCalls: [],
            options: MyAILabSnapshotOptions(maxMessages: 25)
        )
        let held = Conversation(sessionId: "c1")
        held.adopt(snapshot: meta.snapshot)
        XCTAssertEqual(held.items.count, 2)
        guard case .user(let user) = held.items[0] else {
            return XCTFail("expected user message first")
        }
        XCTAssertEqual(user.text, "我的问题")
        guard case .assistant(let assistant) = held.items[1] else {
            return XCTFail("expected assistant message second")
        }
        XCTAssertEqual(assistant.text, "回答")
    }

    @MainActor
    func testLiveUserMessageEventFoldsIntoConversation() {
        let held = Conversation(sessionId: "c1")
        let item = MyAILabSemantics.userMessageEvent(
            seq: 0, turn: 1, messageId: nil, text: "实时提问", images: [],
            rpcId: "req-live", time: 1
        )
        guard let event = item.path("event") else {
            return XCTFail("userMessageEvent 应返回 event 包装")
        }
        held.apply(event: event)
        XCTAssertEqual(held.items.count, 1)
        guard case .user(let user) = held.items[0] else {
            return XCTFail("expected a user turn")
        }
        XCTAssertEqual(user.text, "实时提问")
        XCTAssertEqual(user.rpcId, "req-live")
    }

    func testLiveUserMessageEventMatchesDshTopLevelShape() {
        let event = MyAILabSemantics.userMessageEvent(
            seq: 4, turn: 3, messageId: "m103", text: "实时提问", images: [],
            rpcId: "req-live", time: 1
        )
        let data = event.path("event", "data")
        XCTAssertEqual(data?["role"]?.stringValue, "user")
        XCTAssertEqual(data?["id"]?.stringValue, "m103")
        XCTAssertEqual(data?["turn"]?.intValue, 3)
        XCTAssertEqual(data?["content"]?[0]?["text"]?.stringValue, "实时提问")
        XCTAssertEqual(data?["source"]?["kind"]?.stringValue, "user")
        XCTAssertEqual(data?["source"]?["rpcId"]?.stringValue, "req-live")
        XCTAssertNil(data?["message"], "D2 §2.4 样本 1：data 即 user 消息本体，不再嵌套 message")
    }

    func testEmptySnapshot() {
        let result = MyAILabSemantics.snapshot(messages: [], toolCalls: [], options: MyAILabSnapshotOptions(maxMessages: 25))
        XCTAssertEqual(result.cursor, -1)
        XCTAssertEqual(result.nextSeq, 0)
        XCTAssertEqual(result.snapshot["records"]?.arrayValue?.count, 0)
        XCTAssertEqual(result.snapshot["hasMore"]?.boolValue, false)
        XCTAssertNil(result.snapshot["assistantStream"]?["activeAttempt"])
        XCTAssertEqual(result.snapshot["projections"]?["asOfSeq"]?.intValue, 0)
    }

    func testToolCardsInSnapshot() {
        let rows: [JSONValue] = [
            messageRow(id: 1, role: "user", content: "查一下", createdAt: "2026-10-27T12:00:00.000000+00:00"),
            messageRow(id: 2, role: "assistant", content: "答案", createdAt: "2026-10-27T12:00:10.000000+00:00")
        ]
        let tools: [JSONValue] = [
            .object([
                "seq": .number(10), "call_id": .string("call_1"), "name": .string("web_search"),
                "arguments": .string("{\"query\":\"x\"}"), "output": .string("结果"),
                "truncated": .bool(false), "message_id": .number(2),
                "created_at": .string("2026-10-27T12:00:05.000000+00:00")
            ]),
            .object([
                "seq": .number(11), "call_id": .string("call_2"), "name": .string("url_fetch"),
                "arguments": .string("{}"), "output": .string("截断内容"),
                "truncated": .bool(true), "message_id": .number(2),
                "created_at": .string("2026-10-27T12:00:06.000000+00:00")
            ]),
            .object([
                "seq": .number(12), "call_id": .string("call_3"), "name": .string("slow_tool"),
                "arguments": .string("{}"), "output": .null,
                "truncated": .bool(false), "message_id": .number(2),
                "created_at": .string("2026-10-27T12:00:07.000000+00:00")
            ])
        ]
        let result = MyAILabSemantics.snapshot(messages: rows, toolCalls: tools, options: MyAILabSnapshotOptions(maxMessages: 25))
        let records = result.snapshot["records"]?.arrayValue ?? []
        XCTAssertEqual(records.count, 7)
        XCTAssertEqual(records[1].path("event", "type")?.stringValue, "tool/call")
        XCTAssertEqual(records[1].path("event", "data", "callId")?.stringValue, "call_1")
        XCTAssertEqual(records[1].path("event", "data", "arguments")?.stringValue, "{\"query\":\"x\"}")
        XCTAssertEqual(records[2].path("event", "type")?.stringValue, "tool/result")
        XCTAssertEqual(records[2].path("event", "data", "message", "source", "callId")?.stringValue, "call_1")
        XCTAssertEqual(records[2].path("event", "data", "message", "content")?[0]?["text"]?.stringValue, "结果")
        XCTAssertEqual(records[4].path("event", "type")?.stringValue, "tool/result")
        let truncated = records[4].path("event", "data", "message", "content")?[0]?["text"]?.stringValue ?? ""
        XCTAssertTrue(truncated.hasSuffix("（已截断）"))
        XCTAssertEqual(records[5].path("event", "type")?.stringValue, "tool/call")
        XCTAssertEqual(records[5].path("event", "data", "callId")?.stringValue, "call_3")
        XCTAssertEqual(records[6].path("event", "type")?.stringValue, "assistant/message")
    }

    func testToolCardInferredByCreatedAt() {
        let rows: [JSONValue] = [
            messageRow(id: 1, role: "user", content: "u1", createdAt: "2026-10-27T12:00:00.000000+00:00"),
            messageRow(id: 2, role: "assistant", content: "a1", createdAt: "2026-10-27T12:00:10.000000+00:00"),
            messageRow(id: 3, role: "user", content: "u2", createdAt: "2026-10-27T12:05:00.000000+00:00"),
            messageRow(id: 4, role: "assistant", content: "a2", createdAt: "2026-10-27T12:10:00.000000+00:00")
        ]
        let tools: [JSONValue] = [
            .object([
                "seq": .number(1), "call_id": .string("call_x"), "name": .string("web_search"),
                "arguments": .string("{}"), "output": .string("ok"),
                "truncated": .bool(false), "message_id": .null,
                "created_at": .string("2026-10-27T12:06:00.000000+00:00")
            ])
        ]
        let result = MyAILabSemantics.snapshot(messages: rows, toolCalls: tools, options: MyAILabSnapshotOptions(maxMessages: 25))
        let records = result.snapshot["records"]?.arrayValue ?? []
        let types = records.compactMap { $0.path("event", "type")?.stringValue }
        XCTAssertEqual(types, ["user/message", "tool/call", "tool/result", "assistant/message", "user/message", "assistant/message"])
    }

    func testGeneratingSnapshotTruncatesToStreamOffset() {
        let rows: [JSONValue] = [
            messageRow(id: 1, role: "user", content: "hi", createdAt: "2026-10-27T12:00:00.000000+00:00"),
            messageRow(id: 2, role: "assistant", content: "abcdefghij", reasoning: "想", status: "generating", streamOffset: 4, createdAt: "2026-10-27T12:00:01.000000+00:00")
        ]
        let result = MyAILabSemantics.snapshot(
            messages: rows,
            toolCalls: [],
            options: MyAILabSnapshotOptions(maxMessages: 25, attemptNumbers: [2: 1])
        )
        let records = result.snapshot["records"]?.arrayValue ?? []
        // 生成中的行不再落成完整 assistant/message，只留 turn/start；正文进 activeAttempt.stream。
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0].path("event", "type")?.stringValue, "user/message")
        XCTAssertEqual(records[1].path("event", "type")?.stringValue, "turn/start")
        XCTAssertEqual(result.cursor, 1)
        XCTAssertEqual(result.generating?.mid, 2)
        XCTAssertEqual(result.generating?.turn, 1)
        XCTAssertEqual(result.generating?.attemptId, "m2:1")
        XCTAssertEqual(result.generating?.text, "abcd")
        XCTAssertEqual(result.generating?.reasoning, "想")
        XCTAssertEqual(result.generating?.startedAfterSeq, 0)
        let active = result.snapshot["assistantStream"]?["activeAttempt"]
        XCTAssertEqual(active?["attemptId"]?.stringValue, "m2:1")
        XCTAssertEqual(active?["turn"]?.intValue, 1)
        XCTAssertEqual(active?["step"]?.intValue, 1)
        XCTAssertEqual(active?["startedAfterSeq"]?.intValue, 0)
        let stream = active?["stream"]?.arrayValue ?? []
        XCTAssertEqual(stream.count, 2)
        XCTAssertEqual(stream[0]["type"]?.stringValue, "reasoning-chunks")
        XCTAssertEqual(stream[0]["texts"]?.arrayValue?.compactMap { $0.stringValue }.joined(), "想")
        XCTAssertEqual(stream[1]["type"]?.stringValue, "text-chunks")
        XCTAssertEqual(stream[1]["texts"]?.arrayValue?.compactMap { $0.stringValue }.joined(), "abcd")
        XCTAssertNotNil(stream[1]["time0"])
        let assistantMessages = records.compactMap { record -> String? in
            guard record.path("event", "type")?.stringValue == "assistant/message" else { return nil }
            return record.path("event", "data", "message", "id")?.stringValue
        }
        XCTAssertTrue(assistantMessages.isEmpty)
    }

    func testGeneratingSnapshotZeroOffsetKeepsActiveAttempt() {
        let rows: [JSONValue] = [
            messageRow(id: 1, role: "user", content: "hi", createdAt: "2026-10-27T12:00:00.000000+00:00"),
            messageRow(id: 2, role: "assistant", content: "abcdefghij", status: "generating", streamOffset: 0, createdAt: "2026-10-27T12:00:01.000000+00:00")
        ]
        let result = MyAILabSemantics.snapshot(
            messages: rows,
            toolCalls: [],
            options: MyAILabSnapshotOptions(maxMessages: 25, attemptNumbers: [2: 1])
        )
        let records = result.snapshot["records"]?.arrayValue ?? []
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[1].path("event", "type")?.stringValue, "turn/start")
        XCTAssertEqual(result.generating?.text, "")
        XCTAssertNotNil(result.snapshot["assistantStream"]?["activeAttempt"])
        XCTAssertEqual(result.snapshot["assistantStream"]?["activeAttempt"]?["stream"]?.arrayValue?.count, 0)
        XCTAssertEqual(MyAILabSemantics.truncateCodePoints("😀ab", to: 1), "😀")
        XCTAssertEqual(MyAILabSemantics.truncateCodePoints("三处。", to: 0), "")
        XCTAssertEqual(MyAILabSemantics.truncateCodePoints("三处。", to: 2), "三处")
    }

    func testPageSlicesOlderEvents() {
        let rows: [JSONValue] = [
            messageRow(id: 1, role: "user", content: "u1"),
            messageRow(id: 2, role: "assistant", content: "a1"),
            messageRow(id: 3, role: "user", content: "u2"),
            messageRow(id: 4, role: "assistant", content: "a2")
        ]
        let snapshot = MyAILabSemantics.snapshot(messages: rows, toolCalls: [], options: MyAILabSnapshotOptions(maxMessages: 2))
        XCTAssertEqual(snapshot.snapshot["hasMore"]?.boolValue, true)
        XCTAssertEqual(snapshot.cursor, 3)
        let page = MyAILabSemantics.page(messages: rows, toolCalls: [], throughSeq: 3, beforeSeq: 2, maxMessages: 25)
        let pageSeqs = page["records"]?.arrayValue?.compactMap { $0.path("event", "seq")?.intValue } ?? []
        XCTAssertEqual(pageSeqs, [0, 1])
        XCTAssertEqual(page["hasMore"]?.boolValue, false)
        XCTAssertEqual(page["cursor"]?.intValue, 3)
        let snapshotSeqs = snapshot.snapshot["records"]?.arrayValue?.compactMap { $0.path("event", "seq")?.intValue } ?? []
        XCTAssertEqual(pageSeqs + snapshotSeqs, [0, 1, 2, 3])
        let empty = MyAILabSemantics.page(messages: rows, toolCalls: [], throughSeq: 3, beforeSeq: nil, maxMessages: 25)
        XCTAssertEqual(empty["records"]?.arrayValue?.count, 0)
        XCTAssertEqual(empty["cursor"]?.intValue, 3)
    }

    func testCatalogMapping() {
        let providers: [JSONValue] = [
            .object(["id": .string("p1"), "name": .string("P1"), "has_key": .bool(true), "types": .array([.string("llm")])]),
            .object(["id": .string("p2"), "name": .string("P2"), "has_key": .bool(false), "types": .array([.string("llm")])]),
            .object(["id": .string("p3"), "name": .string("P3"), "has_key": .bool(true), "types": .array([.string("embedding")])])
        ]
        let models: JSONValue = .object(["models": .array([
            .object(["id": .string("m1"), "enabled": .number(1), "type": .string("chat")]),
            .object(["id": .string("m2"), "enabled": .number(0), "type": .string("chat")]),
            .object(["id": .string("m3"), "enabled": .number(1), "type": .string("multimodal")]),
            .object(["id": .string("m4"), "enabled": .number(1), "type": .string("embedding")])
        ])])
        let value = MyAILabSemantics.catalog(
            providers: providers,
            modelsByProvider: ["p1": models],
            defaultSelection: .object(["provider": .string("p1"), "model": .string("m1")])
        )
        XCTAssertEqual(value["groups"]?.arrayValue?.count, 1)
        XCTAssertEqual(value["groups"]?[0]?["id"]?.stringValue, "p1")
        let ids = value["groups"]?[0]?["models"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
        XCTAssertEqual(ids, ["m1", "m3"])
        XCTAssertEqual(value["default"]?["provider"]?.stringValue, "p1")
        XCTAssertEqual(value["default"]?["model"]?.stringValue, "m1")
        XCTAssertEqual(value["failures"]?.arrayValue?.count, 0)
        XCTAssertEqual(value["routableProviders"]?.arrayValue?.compactMap { $0.stringValue } ?? [], ["p1"])
        let fallback = MyAILabSemantics.catalog(providers: providers, modelsByProvider: ["p1": models])
        XCTAssertEqual(fallback["default"]?["model"]?.stringValue, "m1")
        let unavailable = MyAILabSemantics.catalog(
            providers: providers,
            modelsByProvider: ["p1": models],
            defaultSelection: .object(["provider": .string("p1"), "model": .string("m2")])
        )
        XCTAssertEqual(unavailable["default"]?["model"]?.stringValue, "m1")
    }

    func testCatalogAcceptsServerIntegerHasKeyAndKeylessOllama() {
        // 服务端 /api/providers 的 has_key／is_ollama 是 0/1 整数，不是 bool。
        let providers: [JSONValue] = [
            .object([
                "id": .string("p1"), "name": .string("P1"),
                "has_key": .number(1), "is_ollama": .number(0),
                "types": .array([.string("llm")])
            ]),
            .object([
                "id": .string("p2"), "name": .string("P2"),
                "has_key": .number(0), "is_ollama": .number(1),
                "types": .array([.string("llm")])
            ]),
            .object([
                "id": .string("p3"), "name": .string("P3"),
                "has_key": .number(0), "is_ollama": .number(0),
                "types": .array([.string("llm")])
            ])
        ]
        let models: JSONValue = .object(["models": .array([
            .object(["id": .string("m1"), "enabled": .number(1), "type": .string("chat")]),
            .object(["id": .string("m2"), "enabled": .number(1), "type": .string("chat")])
        ])])
        let value = MyAILabSemantics.catalog(
            providers: providers,
            modelsByProvider: ["p1": models, "p2": models]
        )
        XCTAssertEqual(
            value["groups"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? [],
            ["p1", "p2"]
        )
        XCTAssertEqual(
            value["groups"]?[0]?["models"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? [],
            ["m1", "m2"]
        )
    }

    func testCatalogAcceptsBoolEnabledOnModels() {
        let providers: [JSONValue] = [
            .object([
                "id": .string("p1"), "name": .string("P1"),
                "has_key": .number(1), "is_ollama": .number(0),
                "types": .array([.string("llm")])
            ])
        ]
        let models: JSONValue = .object(["models": .array([
            .object(["id": .string("m1"), "enabled": .bool(true), "type": .string("chat")]),
            .object(["id": .string("m2"), "enabled": .bool(false), "type": .string("chat")])
        ])])
        let value = MyAILabSemantics.catalog(
            providers: providers,
            modelsByProvider: ["p1": models]
        )
        XCTAssertEqual(
            value["groups"]?[0]?["models"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? [],
            ["m1"]
        )
    }

    func testQuestionWaterfallMapping() throws {
        let arguments = #"{"questions":[{"id":"q1","question":"选哪种部署方式？","header":"部署","options":[{"label":"A","description":"单机"},{"label":"B"}],"multi_select":false},{"id":"q2","question":"补充说明","multi_select":true}],"timeout":600}"#
        let waterfall = try XCTUnwrap(MyAILabSemantics.questionWaterfall(
            conversationId: "c1",
            callId: "call_q7f3",
            arguments: arguments
        ))
        XCTAssertEqual(waterfall["type"]?.stringValue, "waterfall")
        XCTAssertEqual(waterfall["event"]?.stringValue, "user-questions/request")
        XCTAssertEqual(waterfall["eventId"]?.stringValue, "call_q7f3")
        XCTAssertEqual(waterfall["agentId"]?.stringValue, "c1")
        let questions = waterfall["request"]?["questions"]?.arrayValue ?? []
        XCTAssertEqual(questions.count, 2)
        XCTAssertEqual(questions[0]["multiSelect"]?.boolValue, false)
        XCTAssertEqual(questions[1]["multiSelect"]?.boolValue, true)
        XCTAssertNil(questions[0]["multi_select"])
        XCTAssertNil(questions[0]["intent"])
        XCTAssertEqual(questions[0]["options"]?[0]?["label"]?.stringValue, "A")
        XCTAssertEqual(questions[0]["options"]?[0]?["description"]?.stringValue, "单机")
        XCTAssertEqual(MyAILabSemantics.questionCancel("call_q7f3")["type"]?.stringValue, "cancel")
        XCTAssertEqual(MyAILabSemantics.ready(clientId: "client")["clientId"]?.stringValue, "client")
        XCTAssertNil(MyAILabSemantics.questionWaterfall(conversationId: "c1", callId: "x", arguments: "not-json"))
    }

    // MARK: SSE 仿真

    func testEmitterStreamsChatEvents() {
        let emitter = makeEmitter(mid: 107, sessionId: "c1", turn: 2, attemptId: "m107:1", startedAfterSeq: 3, seqStart: 10)
        var items: [JSONValue] = emitter.announceStart()
        let frames: [MyAILabSSEFrame] = [
            sseFrame(.object(["type": .string("status"), "text": .string("started"), "message_id": .number(107)])),
            sseFrame(.object(["type": .string("reasoning"), "content": .string("先确认边界。")])),
            sseFrame(.object(["type": .string("delta"), "content": .string("三处。")])),
            sseFrame(.object(["type": .string("status"), "text": .string("正在联网搜索…")])),
            sseFrame(.object(["type": .string("tool"), "name": .string("web_search")])),
            sseFrame(.object(["type": .string("delta"), "content": .string("第二处。")])),
            sseFrame(.object([
                "type": .string("done"),
                "model": .string("deepseek-v4.1"),
                "message_id": .number(107),
                "status": .string("done"),
                "usage": .object(["prompt_tokens": .number(8214), "completion_tokens": .number(386)])
            ]))
        ]
        for frame in frames {
            let output = emitter.consume(frame: frame)
            items.append(contentsOf: output.items)
            XCTAssertNil(output.question)
        }
        XCTAssertTrue(emitter.done)
        XCTAssertEqual(emitter.text, "三处。第二处。")
        XCTAssertEqual(emitter.reasoning, "先确认边界。")
        let events = eventItems(items)
        let types = events.compactMap { $0["type"]?.stringValue }
        XCTAssertEqual(types, ["assistant/message", "request/header", "turn/end"])
        let seqs = events.compactMap { $0["seq"]?.intValue }
        XCTAssertEqual(seqs, [10, 11, 12])
        let content = events[0].path("data", "message", "content")?.arrayValue ?? []
        XCTAssertEqual(content[0]["type"]?.stringValue, "reasoning")
        XCTAssertEqual(content[1]["type"]?.stringValue, "text")
        XCTAssertEqual(content[1]["text"]?.stringValue, "三处。第二处。")
        XCTAssertEqual(events[0].path("data", "usage", "inputTokens")?.intValue, 8214)
        XCTAssertEqual(events[0].path("data", "usage", "outputTokens")?.intValue, 386)
        XCTAssertEqual(events[1].path("data", "header", "config", "model")?.stringValue, "deepseek-v4.1")
        XCTAssertEqual(events[2].path("data", "reason", "kind")?.stringValue, "completed")
        let streamFrames = items.compactMap { $0["frame"] }
        XCTAssertEqual(streamFrames.first?["type"]?.stringValue, "start")
        XCTAssertEqual(streamFrames.first?["revision"]?.intValue, 1)
        let chunks = streamFrames.filter { $0["type"]?.stringValue == "chunk" }
        XCTAssertEqual(chunks.compactMap { $0["chunk"]?["type"]?.stringValue }, ["reasoning-delta", "text-delta", "text-delta"])
        XCTAssertEqual(chunks.compactMap { $0["revision"]?.intValue }, [2, 3, 4])
        let end = streamFrames.last
        XCTAssertEqual(end?["type"]?.stringValue, "end")
        XCTAssertEqual(end?["outcome"]?["kind"]?.stringValue, "committed")
        XCTAssertEqual(end?["outcome"]?["seq"]?.intValue, 10)
    }

    func testEmitterQuestionAndToolResult() {
        let arguments = #"{"questions":[{"id":"q1","question":"选哪种部署方式？","header":"部署","options":[{"label":"A","description":"单机"},{"label":"B"}],"multi_select":false},{"id":"q2","question":"补充说明","multi_select":true}],"timeout":600}"#
        let emitter = makeEmitter(mid: 108, sessionId: "c1", turn: 1, attemptId: "m108:1", seqStart: 20)
        var items: [JSONValue] = emitter.announceStart()
        var waterfall: JSONValue? = nil
        var cancels: [String] = []
        let frames: [MyAILabSSEFrame] = [
            sseFrame(.object(["type": .string("status"), "text": .string("started"), "message_id": .number(108)])),
            sseFrame(.object([
                "type": .string("tool_call"),
                "call_id": .string("call_q7f3"),
                "name": .string("ask_user_question"),
                "arguments": .string(arguments),
                "round": .number(1)
            ])),
            sseFrame(.object(["type": .string("question"), "call_id": .string("call_q7f3"), "expires_in_ms": .number(600000)])),
            sseFrame(.object(["type": .string("status"), "text": .string("等待你回答…"), "call_id": .string("call_q7f3"), "remaining_ms": .number(590000)])),
            sseFrame(.object([
                "type": .string("tool_result"),
                "call_id": .string("call_q7f3"),
                "output": .string(#"{"answers":[{"id":"q1","selected":["A"]},{"id":"q2","selected":[],"custom":"用方案二"}]}"#),
                "truncated": .bool(false),
                "round": .number(1)
            ])),
            sseFrame(.object(["type": .string("delta"), "content": .string("按方案二处理。")])),
            sseFrame(.object([
                "type": .string("done"),
                "model": .string("deepseek-v4.1"),
                "message_id": .number(108),
                "status": .string("done")
            ]))
        ]
        for frame in frames {
            let output = emitter.consume(frame: frame)
            items.append(contentsOf: output.items)
            if let question = output.question { waterfall = question }
            cancels.append(contentsOf: output.cancels)
        }
        XCTAssertEqual(waterfall?["type"]?.stringValue, "waterfall")
        XCTAssertEqual(waterfall?["eventId"]?.stringValue, "call_q7f3")
        let questions = waterfall?["request"]?["questions"]?.arrayValue ?? []
        XCTAssertEqual(questions[0]["multiSelect"]?.boolValue, false)
        XCTAssertEqual(questions[1]["multiSelect"]?.boolValue, true)
        XCTAssertEqual(cancels, ["call_q7f3"])
        let events = eventItems(items)
        let types = events.compactMap { $0["type"]?.stringValue }
        XCTAssertEqual(types, ["tool/call", "tool/result", "assistant/message", "request/header", "turn/end"])
        let content = events[2].path("data", "message", "content")?.arrayValue ?? []
        XCTAssertEqual(content[0]["text"]?.stringValue, "按方案二处理。")
        XCTAssertTrue(emitter.done)
    }

    func testEmitterTerminalReasons() {
        func reason(_ frames: [MyAILabSSEFrame]) -> (items: [JSONValue], emitter: MyAILabTurnEmitter) {
            let emitter = makeEmitter(mid: 107, sessionId: "c1", turn: 1, seqStart: 0)
            var items = emitter.announceStart()
            for frame in frames {
                items.append(contentsOf: emitter.consume(frame: frame).items)
            }
            return (items, emitter)
        }
        let errorFrames: [MyAILabSSEFrame] = [
            sseFrame(.object(["type": .string("status"), "text": .string("started"), "message_id": .number(107)])),
            sseFrame(.object(["type": .string("delta"), "content": .string("部分")])),
            sseFrame(.object(["type": .string("error"), "message": .string("模型上游报告失败，已保存已生成内容，可重试")])),
            sseFrame(.object(["type": .string("done"), "message_id": .number(107), "status": .string("error")]))
        ]
        let error = reason(errorFrames)
        let errorEnd = eventItems(error.items).last
        XCTAssertEqual(errorEnd?["data"]?["reason"]?["kind"]?.stringValue, "failed")
        XCTAssertEqual(errorEnd?["data"]?["reason"]?["error"]?["message"]?.stringValue, "模型上游报告失败，已保存已生成内容，可重试")
        let errorTypes = eventItems(error.items).compactMap { $0["type"]?.stringValue }
        XCTAssertEqual(errorTypes, ["assistant/message", "turn/end"])
        let errorFramesEnd = error.items.compactMap { $0["frame"] }.last
        XCTAssertEqual(errorFramesEnd?["outcome"]?["kind"]?.stringValue, "committed")

        let stoppedFrames: [MyAILabSSEFrame] = [
            sseFrame(.object(["type": .string("status"), "text": .string("started"), "message_id": .number(107)])),
            sseFrame(.object(["type": .string("delta"), "content": .string("部分")])),
            sseFrame(.object(["type": .string("done"), "message_id": .number(107), "status": .string("stopped")]))
        ]
        let stopped = reason(stoppedFrames)
        let stoppedEnd = eventItems(stopped.items).last
        XCTAssertEqual(stoppedEnd?["data"]?["reason"]?["kind"]?.stringValue, "cancelled")
        XCTAssertNil(stoppedEnd?["data"]?["reason"]?["error"])

        let emptyErrorFrames: [MyAILabSSEFrame] = [
            sseFrame(.object(["type": .string("status"), "text": .string("started"), "message_id": .number(107)])),
            sseFrame(.object(["type": .string("error"), "message": .string("失败")])),
            sseFrame(.object(["type": .string("done"), "message_id": .number(107), "status": .string("error")]))
        ]
        let emptyError = reason(emptyErrorFrames)
        let emptyTypes = eventItems(emptyError.items).compactMap { $0["type"]?.stringValue }
        XCTAssertEqual(emptyTypes, ["turn/end"])
        let emptyEnd = emptyError.items.compactMap { $0["frame"] }.last
        XCTAssertEqual(emptyEnd?["outcome"]?["kind"]?.stringValue, "abandoned")
        let emptyReason = eventItems(emptyError.items).last
        XCTAssertEqual(emptyReason?["data"]?["reason"]?["error"]?["message"]?.stringValue, "失败")
    }

    // MARK: 会话运行时

    func testRuntimeBuffersAndKeepsResumeTask() async {
        let runtime = MyAILabSessionRuntime(sessionId: "c1")
        let token = UUID()
        runtime.beginLiveState(
            mid: 1,
            token: token,
            turn: 1,
            step: 1,
            attemptId: "m1:1",
            startedAfterSeq: 0,
            text: "",
            reasoning: ""
        )
        let subscription = runtime.subscribe()
        let event = MyAILabSemantics.eventItem(type: "turn/start", seq: 0, time: 1, data: .object(["turn": .number(1)]))
        runtime.publish(mid: 1, token: token, items: [event], liveText: "a", liveReasoning: "")
        runtime.attach(subscriber: subscription.subscriber, snapshot: .object(["type": .string("snapshot")]))
        let reader = Task { () -> [JSONValue] in
            var iterator = subscription.stream.makeAsyncIterator()
            var items: [JSONValue] = []
            for _ in 0..<2 {
                if let item = try? await iterator.next() { items.append(item) } else { break }
            }
            return items
        }
        let items = await reader.value
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0]["type"]?.stringValue, "snapshot")
        XCTAssertEqual(items[1]["type"]?.stringValue, "event")

        let resumeToken = UUID()
        XCTAssertTrue(runtime.reserveTaskIfAbsent(token: resumeToken, mid: 42))
        let resume = Task<Void, Never> {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
        }
        runtime.attachTask(token: resumeToken, task: resume)
        subscription.subscriber.finish()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(runtime.hasStreamTask(mid: 42))
        XCTAssertFalse(resume.isCancelled)
        runtime.cancelAllTasks()
        XCTAssertTrue(resume.isCancelled)
        await resume.value
    }

    func testRuntimeTurnAssignment() {
        let runtime = MyAILabSessionRuntime(sessionId: "c1")
        runtime.ingestHistory([
            messageRow(id: 1, role: "user", content: "u1"),
            messageRow(id: 2, role: "assistant", content: "a1"),
            messageRow(id: 3, role: "user", content: "u2"),
            messageRow(id: 4, role: "assistant", content: "a2")
        ])
        XCTAssertEqual(runtime.latestAssistantMid, 4)
        XCTAssertEqual(runtime.turnForPrompt(mid: 5), 3)
        XCTAssertEqual(runtime.turnForPrompt(mid: 4), 2)
        XCTAssertEqual(runtime.noteAttempt(mid: 4), 1)
        XCTAssertEqual(runtime.noteAttempt(mid: 4), 2)
        XCTAssertEqual(runtime.attemptNumbers()[4] ?? 0, 2)
    }

    // MARK: 传输层分派（假 HTTP）

    func testTransportSessionListAndUnsupported() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations", .array([
            .object([
                "id": .string("c1"),
                "title": .string("T"),
                "updated_at": .string("2026-10-27T12:40:19.900341+00:00"),
                "generating": .bool(false),
                "message_count": .number(2)
            ])
        ]))
        let transport = MyAILabTransport(http: fake)
        let value = try await transport.call("session/list", .object(["_request": .emptyObject]))
        XCTAssertEqual(value["items"]?[0]?["sessionId"]?.stringValue, "c1")
        XCTAssertEqual(value["items"]?[0]?["projections"]?["values"]?["title"]?.stringValue, "T")
        do {
            let stream = await transport.open("session/searchStream", .object(["request": .object(["query": .string("x")])]))
            var iterator = stream.items.makeAsyncIterator()
            _ = try await iterator.next()
            XCTFail("expected CallError")
        } catch let error as CallError {
            XCTAssertEqual(error.code, "internal")
            XCTAssertTrue(error.message.contains("会话全文搜索"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        do {
            _ = try await transport.call("directoryPicker/list", .object(["path": .string("/")]))
            XCTFail("expected CallError")
        } catch let error as CallError {
            XCTAssertEqual(error.code, "directory-picker/unavailable")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        await transport.close()
    }

    func testWorkspaceFollowBaselineCarriesArchivedIds() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "archived": .number(1)]),
            .object(["id": .string("c2"), "archived": .number(0)]),
            .object(["id": .string("c3"), "archived": .bool(true)])
        ]))
        let transport = MyAILabTransport(http: fake)
        let stream = await transport.open("workspace/follow", .emptyObject)
        var iterator = stream.items.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first?["type"]?.stringValue, "baseline")
        let archived = first?["value"]?["archivedSessionIds"]?.arrayValue?.compactMap(\.stringValue)
        XCTAssertEqual(archived ?? [], ["c1", "c3"])
        stream.cancel()
        await transport.close()
    }

    func testWorkspaceFollowFailureDoesNotEmitEmptyArchivedBaseline() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setError("/api/conversations", CallError(code: "internal", message: "boom"))
        let transport = MyAILabTransport(http: fake)
        let stream = await transport.open("workspace/follow", .emptyObject)
        var iterator = stream.items.makeAsyncIterator()
        do {
            let first = try await iterator.next()
            XCTFail("失败时不应给出 baseline：\(String(describing: first))")
        } catch {
            // 取不到归档集：工作区流失败（等下次重开），不能拿空归档集清掉主列表的归档状态。
        }
        stream.cancel()
        await transport.close()
    }

    func testTransportModelsCatalog() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/providers", .array([
            .object([
                "id": .string("p1"), "name": .string("P1"),
                "has_key": .bool(true), "types": .array([.string("llm")])
            ])
        ]))
        fake.setResponse("/api/providers/p1/models", .object(["models": .array([
            .object(["id": .string("m1"), "enabled": .number(1), "type": .string("chat")])
        ])]))
        let transport = MyAILabTransport(http: fake)
        let value = try await transport.call("models/catalog", .emptyObject)
        XCTAssertEqual(value["groups"]?[0]?["id"]?.stringValue, "p1")
        XCTAssertEqual(value["groups"]?[0]?["models"]?[0]?["id"]?.stringValue, "m1")
        XCTAssertEqual(value["default"]?["provider"]?.stringValue, "p1")
        XCTAssertEqual(value["default"]?["model"]?.stringValue, "m1")
        await transport.close()
    }

    // MARK: 新建对话：本地 UUID 占位，首条消息才由 /api/chat 建会话

    func testCreateSessionIsLocalUntilFirstPrompt() async throws {
        let fake = FakeMyAILabHTTP()
        let transport = MyAILabTransport(http: fake)
        let created = try await transport.call("session/create", .object(["request": .emptyObject]))
        let pending = try XCTUnwrap(created["sessionId"]?.stringValue)
        XCTAssertNotNil(UUID(uuidString: pending))
        XCTAssertEqual(pending, pending.lowercased())
        XCTAssertFalse(fake.requests.contains { $0.path.hasPrefix("/api/conversations") })

        let follow = await transport.open("session/follow", .object(["request": .object([
            "address": .object(["sessionId": .string(pending)]),
            "maxMessages": .number(25)
        ])]))
        var iterator = follow.items.makeAsyncIterator()
        let snapshot = try await iterator.next()
        XCTAssertEqual(snapshot?["type"]?.stringValue, "snapshot")
        XCTAssertEqual(snapshot?["records"]?.arrayValue?.count, 0)
        follow.cancel()
        XCTAssertFalse(fake.requests.contains { $0.path.hasPrefix("/api/conversations") })

        let page = try await transport.call("session/events", .object(["request": .object([
            "address": .object(["sessionId": .string(pending)]),
            "beforeSeq": .number(1),
            "maxMessages": .number(25)
        ])]))
        XCTAssertEqual(page["records"]?.arrayValue?.count, 0)
        XCTAssertFalse(fake.requests.contains { $0.path.hasPrefix("/api/conversations") })

        fake.setResponse("/api/conversations/\(pending)/messages", .array([]))
        fake.setResponse("/api/conversations", .array([]))
        let promptArgs: JSONValue = .object(["request": .object([
            "requestId": .string("req-pending"),
            "sessionId": .string(pending),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let outcome = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                _ = try await transport.call("session/prompt", promptArgs)
                return "prompt"
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return "timeout"
            }
            let first = try await group.next() ?? "none"
            group.cancelAll()
            return first
        }
        XCTAssertEqual(outcome, "prompt")
        let chat = fake.requests.first { $0.method == "POST" && $0.path == "/api/chat" }
        XCTAssertEqual(chat?.body?["new_conversation_id"]?.stringValue, pending)
        XCTAssertNil(chat?.body?["conversation_id"]?.stringValue)
        XCTAssertFalse(fake.requests.contains { $0.method == "POST" && $0.path == "/api/conversations" })
        fake.finishPromptStream()
        await transport.close()
    }

    func testPendingSessionRenameIsSentWhenFirstPromptAccepted() async throws {
        let fake = FakeMyAILabHTTP()
        let transport = MyAILabTransport(http: fake)
        let created = try await transport.call("session/create", .object(["request": .emptyObject]))
        let pending = try XCTUnwrap(created["sessionId"]?.stringValue)
        _ = try await transport.call("session/rename", .object(["request": .object([
            "sessionId": .string(pending),
            "title": .string("我的新对话")
        ])]))
        XCTAssertFalse(fake.requests.contains { $0.method == "PATCH" })
        let projections = try await transport.call("session/projections", .object(["request": .object([
            "sessionId": .string(pending)
        ])]))
        XCTAssertEqual(projections["values"]?["title"]?.stringValue, "我的新对话")
        XCTAssertFalse(fake.requests.contains { $0.path.hasPrefix("/api/conversations") })

        fake.setResponse("/api/conversations/\(pending)/messages", .array([]))
        fake.setResponse("/api/conversations", .array([]))
        let promptArgs: JSONValue = .object(["request": .object([
            "requestId": .string("req-rename"),
            "sessionId": .string(pending),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let outcome = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                _ = try await transport.call("session/prompt", promptArgs)
                return "prompt"
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return "timeout"
            }
            let first = try await group.next() ?? "none"
            group.cancelAll()
            return first
        }
        XCTAssertEqual(outcome, "prompt")
        let chat = fake.requests.first { $0.method == "POST" && $0.path == "/api/chat" }
        XCTAssertEqual(chat?.body?["new_conversation_id"]?.stringValue, pending)
        XCTAssertNil(chat?.body?["conversation_id"]?.stringValue)
        let patches = fake.requests.filter {
            $0.method == "PATCH" && $0.path == "/api/conversations/\(pending)"
        }
        XCTAssertEqual(patches.count, 1)
        XCTAssertEqual(patches.first?.body?["title"]?.stringValue, "我的新对话")
        fake.finishPromptStream()
        await transport.close()
    }

    func testPromptCleansUpEmptyConversationWhenChatFails() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setSSEError("POST", "/api/chat", CallError(code: "internal", message: "boom"))
        let transport = MyAILabTransport(http: fake)
        let created = try await transport.call("session/create", .object(["request": .emptyObject]))
        let pending = try XCTUnwrap(created["sessionId"]?.stringValue)
        fake.setResponse("/api/conversations/\(pending)/messages", .array([]))
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-cleanup"),
            "sessionId": .string(pending),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        do {
            _ = try await transport.call("session/prompt", args)
            XCTFail("expected prompt to throw")
        } catch {
            // 预期失败：首条消息没发出去
        }
        let deletes = fake.requests.filter {
            $0.method == "DELETE" && $0.path == "/api/conversations/\(pending)"
        }
        XCTAssertEqual(deletes.count, 1)
        // 会话未留下：仍处于本地占位，改名只暂存、不发 PATCH。
        _ = try await transport.call("session/rename", .object(["request": .object([
            "sessionId": .string(pending),
            "title": .string("仍未落库")
        ])]))
        XCTAssertFalse(fake.requests.contains { $0.method == "PATCH" })
        await transport.close()
    }

    func testPromptKeepsConversationWithMessagesWhenChatFails() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setSSEError("POST", "/api/chat", CallError(code: "internal", message: "boom"))
        let transport = MyAILabTransport(http: fake)
        let created = try await transport.call("session/create", .object(["request": .emptyObject]))
        let pending = try XCTUnwrap(created["sessionId"]?.stringValue)
        fake.setResponse("/api/conversations/\(pending)/messages", .array([
            messageRow(id: 1, role: "user", content: "hi")
        ]))
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-keep"),
            "sessionId": .string(pending),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        do {
            _ = try await transport.call("session/prompt", args)
            XCTFail("expected prompt to throw")
        } catch {
            // 预期失败：首条消息没发出去
        }
        XCTAssertFalse(fake.requests.contains { $0.method == "DELETE" })
        // 已有消息说明服务端已受理：占位已去掉，改名走真实 PATCH。
        _ = try await transport.call("session/rename", .object(["request": .object([
            "sessionId": .string(pending),
            "title": .string("已落成")
        ])]))
        let patches = fake.requests.filter {
            $0.method == "PATCH" && $0.path == "/api/conversations/\(pending)"
        }
        XCTAssertEqual(patches.count, 1)
        XCTAssertEqual(patches.first?.body?["title"]?.stringValue, "已落成")
        await transport.close()
    }

    func testTransportProjectionsAndSelectModel() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations", .array([
            .object([
                "id": .string("c1"),
                "title": .string("T"),
                "model": .string("m1"),
                "model_provider_id": .string("p1")
            ])
        ]))
        let transport = MyAILabTransport(http: fake)
        _ = try await transport.call("session/selectModel", .object(["request": .object([
            "sessionId": .string("c1"),
            "provider": .string("p2"),
            "model": .string("m2")
        ])]))
        let value = try await transport.call("session/projections", .object(["request": .object([
            "sessionId": .string("c1")
        ])]))
        XCTAssertEqual(value["values"]?["title"]?.stringValue, "T")
        XCTAssertEqual(value["values"]?["modelSelection"]?["next"]?["provider"]?.stringValue, "p2")
        XCTAssertEqual(value["values"]?["modelSelection"]?["next"]?["model"]?.stringValue, "m2")
        await transport.close()
    }

    func testTransportFollowSnapshot() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi", createdAt: "2026-10-27T12:00:00.000000+00:00"),
            messageRow(id: 2, role: "assistant", content: "hello", reasoning: "think", createdAt: "2026-10-27T12:00:01.000000+00:00")
        ]))
        fake.setResponse("/api/conversations/c1/tool-calls", .object([
            "items": .array([]), "has_more": .bool(false), "next_before_seq": .null
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        let transport = MyAILabTransport(http: fake)
        let stream = await transport.open("session/follow", .object(["request": .object([
            "address": .object(["kind": .string("session"), "sessionId": .string("c1")]),
            "assistantStream": .bool(true),
            "maxMessages": .number(25)
        ])]))
        let reader = Task { () -> JSONValue? in
            var iterator = stream.items.makeAsyncIterator()
            return try? await iterator.next()
        }
        let first = await reader.value
        XCTAssertEqual(first?["type"]?.stringValue, "snapshot")
        XCTAssertEqual(first?["records"]?.arrayValue?.count, 2)
        XCTAssertEqual(first?["projections"]?["values"]?["title"]?.stringValue, "T")
        stream.cancel()
        await transport.close()
    }

    func testTransportPage() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "u1"),
            messageRow(id: 2, role: "assistant", content: "a1"),
            messageRow(id: 3, role: "user", content: "u2"),
            messageRow(id: 4, role: "assistant", content: "a2")
        ]))
        fake.setResponse("/api/conversations/c1/tool-calls", .object([
            "items": .array([]), "has_more": .bool(false), "next_before_seq": .null
        ]))
        let transport = MyAILabTransport(http: fake)
        let value = try await transport.call("session/events", .object(["request": .object([
            "address": .object(["kind": .string("session"), "sessionId": .string("c1")]),
            "throughSeq": .number(3),
            "beforeSeq": .number(2),
            "maxMessages": .number(25)
        ])]))
        XCTAssertEqual(value["records"]?.arrayValue?.count, 2)
        XCTAssertEqual(value["hasMore"]?.boolValue, false)
        XCTAssertEqual(value["cursor"]?.intValue, 3)
        await transport.close()
    }

    func testTransportPromptReturnsOnAcceptedResponseWithoutFrames() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([]))
        fake.setPromptStartFrames(false)
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-1"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let result = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                _ = try await transport.call("session/prompt", args)
                return "prompt"
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return "timeout"
            }
            let first = try await group.next() ?? "none"
            group.cancelAll()
            return first
        }
        XCTAssertEqual(result, "prompt")
        fake.finishPromptStream()
        await transport.close()
    }

    func testPromptStreamInterruptionRefetchesAndResumes() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "hello", status: "generating", streamOffset: 3)
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        fake.setResumeFrames([
            sseFrame(.object([
                "type": .string("status"),
                "text": .string("started"),
                "message_id": .number(107)
            ])),
            sseFrame(.object(["type": .string("delta"), "content": .string("lo")])),
            sseFrame(.object([
                "type": .string("done"),
                "message_id": .number(107),
                "status": .string("done"),
                "model": .string("m2"),
                "provider_id": .string("p2")
            ]))
        ])
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-resume"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        _ = try await transport.call("session/prompt", args)
        fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("he")]))
        fake.finishPromptStream()

        var resumed = false
        for _ in 0..<200 {
            if fake.requests.contains(where: { $0.method == "GET" && $0.path == "/api/chat/stream/107" }) {
                resumed = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(resumed, "意外中断应重取快照并按 mid 续流")

        var selectionModel: String?
        for _ in 0..<200 {
            let value = try await transport.call("session/projections", .object([
                "request": .object(["sessionId": .string("c1")])
            ]))
            selectionModel = value["values"]?["modelSelection"]?["next"]?["model"]?.stringValue
            if selectionModel == "m2" { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(selectionModel, "m2")
        await transport.close()
    }

    func testPromptStreamTerminalStatusReconcilesFinalSnapshot() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "hello", status: "generating", streamOffset: 3)
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-terminal"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        _ = try await transport.call("session/prompt", args)
        fake.sendPromptFrame(.object([
            "type": .string("status"),
            "text": .string("回答被截断（上游提前结束），已保留部分内容"),
            "state": .string("incomplete")
        ]))
        // 服务端已经落终稿；App 在 done 前断流时应重取快照并采纳它。
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "hello", status: "done")
        ]))
        fake.finishPromptStream()

        var reconciled = false
        for _ in 0..<200 {
            let messageGets = fake.requests.filter {
                $0.method == "GET" && $0.path == "/api/conversations/c1/messages"
            }.count
            if messageGets >= 2 {
                reconciled = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(reconciled, "终态提示后断流也应重取快照核对")
        XCTAssertFalse(fake.requests.contains { $0.method == "GET" && $0.path == "/api/chat/stream/107" },
                       "快照已是终稿时不应再续流")
        await transport.close()
    }


    func testPromptStreamResolvesMidFromSnapshotAndRecordsRpcId() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "hel", status: "generating", streamOffset: 3)
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        fake.setPromptStartFrames(false)
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-early"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let call = Task { try await transport.call("session/prompt", args) }
        defer { call.cancel() }
        var posted = false
        for _ in 0..<200 {
            if fake.requests.contains(where: { $0.method == "POST" && $0.path == "/api/chat" }),
               fake.hasPromptStream {
                posted = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(posted)
        guard posted else { return }
        fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("lo")]))
        let value = try await call.value
        XCTAssertEqual(value["ok"]?.boolValue, true)

        let follow = await transport.open("session/follow", .object(["request": .object([
            "address": .object(["kind": .string("session"), "sessionId": .string("c1")]),
            "assistantStream": .bool(true),
            "maxMessages": .number(25)
        ])]))
        var iterator = follow.items.makeAsyncIterator()
        let snapshot = try await iterator.next()
        let records = snapshot?["records"]?.arrayValue ?? []
        let user = records.first { record in
            record.path("event", "type")?.stringValue == "user/message"
        }
        XCTAssertEqual(
            user?.path("event", "data", "source", "rpcId")?.stringValue,
            "req-early"
        )
        follow.cancel()
        fake.sendPromptFrame(.object([
            "type": .string("done"),
            "message_id": .number(107),
            "status": .string("done")
        ]))
        fake.finishPromptStream()
        await transport.close()
    }

    func testPromptStreamWithoutStartedStatusResolvesFromDone() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        fake.setPromptStartFrames(false)
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-no-start"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let call = Task { try await transport.call("session/prompt", args) }
        defer { call.cancel() }
        var posted = false
        for _ in 0..<200 {
            if fake.requests.contains(where: { $0.method == "POST" && $0.path == "/api/chat" }),
               fake.hasPromptStream {
                posted = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(posted)
        guard posted else { return }
        fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("hello")]))
        fake.sendPromptFrame(.object([
            "type": .string("done"),
            "message_id": .number(107),
            "status": .string("done"),
            "model": .string("m2"),
            "provider_id": .string("p2")
        ]))
        let value = try await call.value
        XCTAssertEqual(value["ok"]?.boolValue, true)
        var model: String?
        for _ in 0..<200 {
            let projections = try await transport.call("session/projections", .object([
                "request": .object(["sessionId": .string("c1")])
            ]))
            model = projections["values"]?["modelSelection"]?["next"]?["model"]?.stringValue
            if model == "m2" { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model, "m2")
        XCTAssertFalse(fake.requests.contains { $0.method == "GET" && $0.path == "/api/chat/stream/107" })
        await transport.close()
    }

    func testPromptStreamWithoutStartedStatusFallsBackToSnapshot() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "hello", status: "generating", streamOffset: 3)
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        fake.setResumeFrames([
            sseFrame(.object([
                "type": .string("status"),
                "text": .string("started"),
                "message_id": .number(107)
            ])),
            sseFrame(.object(["type": .string("delta"), "content": .string("lo")])),
            sseFrame(.object([
                "type": .string("done"),
                "message_id": .number(107),
                "status": .string("done")
            ]))
        ])
        fake.setPromptStartFrames(false)
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-no-start-resume"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let call = Task { try await transport.call("session/prompt", args) }
        defer { call.cancel() }
        var posted = false
        for _ in 0..<200 {
            if fake.requests.contains(where: { $0.method == "POST" && $0.path == "/api/chat" }),
               fake.hasPromptStream {
                posted = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(posted)
        guard posted else { return }
        fake.finishPromptStream()
        let value = try await call.value
        XCTAssertEqual(value["ok"]?.boolValue, true)
        var resumed = false
        for _ in 0..<200 {
            if fake.requests.contains(where: { $0.method == "GET" && $0.path == "/api/chat/stream/107" }) {
                resumed = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(resumed, "首帧缺失后应按快照定位 mid 并续流")
        await transport.close()
    }

    func testPromptStreamWithoutStartedStatusAndSnapshotFailsAfterAccepted() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([]))
        fake.setPromptStartFrames(false)
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-no-start-fail"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let call = Task { try await transport.call("session/prompt", args) }
        defer { call.cancel() }
        var posted = false
        for _ in 0..<200 {
            if fake.requests.contains(where: { $0.method == "POST" && $0.path == "/api/chat" }),
               fake.hasPromptStream {
                posted = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(posted)
        guard posted else { return }
        let value = try await call.value
        XCTAssertEqual(value["ok"]?.boolValue, true)
        fake.finishPromptStream()
        var snapshotTried = false
        for _ in 0..<200 {
            let gets = fake.requests.filter {
                $0.method == "GET" && $0.path == "/api/conversations/c1/messages"
            }.count
            if gets >= 3 {
                snapshotTried = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(snapshotTried, "首帧缺失且快照失败时后台仍会尝试定位一次")
        XCTAssertFalse(fake.requests.contains { $0.method == "GET" && $0.path == "/api/chat/stream/107" })
        await transport.close()
    }

    func testTransportCancelUsesLatestAssistantMid() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 2, role: "assistant", content: "hello")
        ]))
        let transport = MyAILabTransport(http: fake)
        _ = try await transport.call("session/cancel", .object(["request": .object([
            "sessionId": .string("c1")
        ])]))
        let requests = fake.requests
        XCTAssertTrue(requests.contains { $0.method == "POST" && $0.path == "/api/chat/2/stop" })
        await transport.close()
    }

    func testTransportEventsReadyAndAnswer() async throws {
        let fake = FakeMyAILabHTTP()
        let transport = MyAILabTransport(http: fake)
        let stream = await transport.open("$events", .emptyObject)
        let reader = Task { () -> JSONValue? in
            var iterator = stream.items.makeAsyncIterator()
            return try? await iterator.next()
        }
        let ready = await reader.value
        XCTAssertEqual(ready?["type"]?.stringValue, "ready")
        let clientId = ready?["clientId"]?.stringValue ?? ""
        do {
            _ = try await transport.call("$events/result", .object([
                "clientId": .string("wrong"),
                "eventId": .string("call_1"),
                "outcome": .object(["kind": .string("result"), "value": .object(["answers": .array([])])])
            ]))
            XCTFail("expected CallError")
        } catch let error as CallError {
            XCTAssertEqual(error.code, "internal")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        let value = try await transport.call("$events/result", .object([
            "clientId": .string(clientId),
            "eventId": .string("call_1"),
            "outcome": .object([
                "kind": .string("result"),
                "value": .object(["answers": .array([
                    .object(["id": .string("q1"), "selected": .array([.string("A")])])
                ])])
            ])
        ]))
        XCTAssertEqual(value["ok"]?.boolValue, true)
        XCTAssertEqual(fake.answerCalls.count, 1)
        XCTAssertEqual(fake.answerCalls[0].callId, "call_1")
        stream.cancel()
        await transport.close()
    }

    // MARK: 审查修复回归

    func testCatalogCollectsProviderFailuresAndKeepsCancellation() async throws {
        let provider: (String) -> JSONValue = { id in
            .object([
                "id": .string(id),
                "name": .string(id.uppercased()),
                "has_key": .bool(true),
                "types": .array([.string("llm")])
            ])
        }
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/providers", .array([provider("p1"), provider("p2")]))
        fake.setResponse("/api/providers/p1/models", .object(["models": .array([
            .object(["id": .string("m1"), "enabled": .number(1), "type": .string("chat")])
        ])]))
        fake.setError("/api/providers/p2/models", CallError(code: "internal", message: "boom"))
        let transport = MyAILabTransport(http: fake)
        let value = try await transport.call("models/catalog", .emptyObject)
        XCTAssertEqual(value["groups"]?.arrayValue?.count, 2)
        let failures = value["failures"]?.arrayValue ?? []
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures[0]["id"]?.stringValue, "p2")
        XCTAssertEqual(failures[0]["name"]?.stringValue, "P2")
        XCTAssertEqual(failures[0]["message"]?.stringValue, "boom")
        await transport.close()

        let cancelFake = FakeMyAILabHTTP()
        cancelFake.setResponse("/api/providers", .array([provider("p1")]))
        cancelFake.setError("/api/providers/p1/models", CancellationError())
        let cancelTransport = MyAILabTransport(http: cancelFake)
        do {
            _ = try await cancelTransport.call("models/catalog", .emptyObject)
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        await cancelTransport.close()
    }

    func testProjectionsResolveProviderFromCatalogMapping() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/providers", .array([
            .object([
                "id": .string("p1"), "name": .string("P1"),
                "has_key": .bool(true), "types": .array([.string("llm")])
            ])
        ]))
        fake.setResponse("/api/providers/p1/models", .object(["models": .array([
            .object(["id": .string("m1"), "enabled": .number(1), "type": .string("chat")])
        ])]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T"), "model": .string("m1")])
        ]))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object(["sessionId": .string("c1")])])
        let before = try await transport.call("session/projections", args)
        XCTAssertEqual(before["values"]?["modelSelection"]?["next"]?["model"]?.stringValue, "m1")
        XCTAssertEqual(before["values"]?["modelSelection"]?["next"]?["provider"]?.stringValue, "")
        _ = try await transport.call("models/catalog", .emptyObject)
        let after = try await transport.call("session/projections", args)
        XCTAssertEqual(after["values"]?["modelSelection"]?["next"]?["provider"]?.stringValue, "p1")
        XCTAssertEqual(after["values"]?["modelSelection"]?["next"]?["model"]?.stringValue, "m1")
        let conversationGets = fake.requests.filter {
            $0.method == "GET" && $0.path == "/api/conversations"
        }.count
        XCTAssertEqual(conversationGets, 1)
        await transport.close()
    }

    func testDoneModelUpdatesProjections() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-done"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        _ = try await transport.call("session/prompt", args)
        fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("hello")]))
        fake.sendPromptFrame(.object([
            "type": .string("done"),
            "message_id": .number(107),
            "status": .string("done"),
            "model": .string("m2"),
            "provider_id": .string("p2")
        ]))
        var matched = false
        for _ in 0..<100 {
            let value = try await transport.call("session/projections", .object([
                "request": .object(["sessionId": .string("c1")])
            ]))
            let next = value["values"]?["modelSelection"]?["next"]
            if next?["model"]?.stringValue == "m2" {
                XCTAssertEqual(next?["provider"]?.stringValue, "p2")
                matched = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(matched)
        await transport.close()
    }

    func testTransportCancelStopsEveryGeneratingRow() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "u1"),
            messageRow(id: 2, role: "assistant", content: "a1"),
            messageRow(id: 3, role: "user", content: "u2"),
            messageRow(id: 4, role: "assistant", content: "a2", status: "generating"),
            messageRow(id: 5, role: "user", content: "u3"),
            messageRow(id: 6, role: "assistant", content: "a3", status: "generating")
        ]))
        let transport = MyAILabTransport(http: fake)
        _ = try await transport.call("session/cancel", .object(["request": .object([
            "sessionId": .string("c1")
        ])]))
        let stops = fake.requests
            .filter { $0.method == "POST" && $0.path.hasSuffix("/stop") }
            .map { $0.path }
        XCTAssertEqual(stops, ["/api/chat/4/stop", "/api/chat/6/stop"])
        await transport.close()
    }

    func testTransportCancelSurfacesFetchError() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setError("/api/conversations/c1/messages", CallError(code: "internal", message: "boom"))
        let transport = MyAILabTransport(http: fake)
        do {
            _ = try await transport.call("session/cancel", .object(["request": .object([
                "sessionId": .string("c1")
            ])]))
            XCTFail("expected CallError")
        } catch let error as CallError {
            XCTAssertEqual(error.message, "boom")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertFalse(fake.requests.contains { $0.method == "POST" && $0.path.hasSuffix("/stop") })
        await transport.close()
    }

    func testTransportPageUsesFollowSnapshotCache() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "u1"),
            messageRow(id: 2, role: "assistant", content: "a1"),
            messageRow(id: 3, role: "user", content: "u2"),
            messageRow(id: 4, role: "assistant", content: "a2")
        ]))
        fake.setResponse("/api/conversations/c1/tool-calls", .object([
            "items": .array([]), "has_more": .bool(false), "next_before_seq": .null
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        let transport = MyAILabTransport(http: fake)
        let follow = await transport.open("session/follow", .object(["request": .object([
            "address": .object(["kind": .string("session"), "sessionId": .string("c1")]),
            "assistantStream": .bool(true),
            "maxMessages": .number(25)
        ])]))
        let first = await Task { () -> JSONValue? in
            var iterator = follow.items.makeAsyncIterator()
            return try? await iterator.next()
        }.value
        XCTAssertEqual(first?["type"]?.stringValue, "snapshot")
        let page = try await transport.call("session/events", .object(["request": .object([
            "address": .object(["kind": .string("session"), "sessionId": .string("c1")]),
            "throughSeq": .number(3),
            "beforeSeq": .number(2),
            "maxMessages": .number(25)
        ])]))
        XCTAssertEqual(page["records"]?.arrayValue?.count, 2)
        let messageGets = fake.requests.filter {
            $0.method == "GET" && $0.path == "/api/conversations/c1/messages"
        }.count
        let toolGets = fake.requests.filter {
            $0.method == "GET" && $0.path == "/api/conversations/c1/tool-calls"
        }.count
        XCTAssertEqual(messageGets, 1)
        XCTAssertEqual(toolGets, 1)
        follow.cancel()
        await transport.close()
    }

    func testDuplicateAcceptedResumesDuplicateMid() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "partial", status: "generating"),
            messageRow(id: 3, role: "user", content: "again"),
            messageRow(id: 200, role: "assistant", content: "abc", status: "generating")
        ]))
        fake.setSSEError("POST", "/api/chat", MyAILabDuplicateError(
            endpoint: "chat", messageId: 107, state: "accepted"
        ))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-dup"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let value = try await transport.call("session/prompt", args)
        XCTAssertEqual(value["ok"]?.boolValue, true)
        var streamed = false
        for _ in 0..<100 {
            if fake.requests.contains(where: { $0.method == "GET" && $0.path == "/api/chat/stream/107" }) {
                streamed = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(streamed)
        XCTAssertFalse(fake.requests.contains { $0.method == "GET" && $0.path == "/api/chat/stream/200" })
        await transport.close()
    }

    func testPromptInvalidatesPageCache() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "u1"),
            messageRow(id: 2, role: "assistant", content: "a1"),
            messageRow(id: 3, role: "user", content: "u2"),
            messageRow(id: 4, role: "assistant", content: "a2")
        ]))
        fake.setResponse("/api/conversations/c1/tool-calls", .object([
            "items": .array([]), "has_more": .bool(false), "next_before_seq": .null
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        let transport = MyAILabTransport(http: fake)
        let follow = await transport.open("session/follow", .object(["request": .object([
            "address": .object(["kind": .string("session"), "sessionId": .string("c1")]),
            "assistantStream": .bool(true),
            "maxMessages": .number(25)
        ])]))
        let first = await Task { () -> JSONValue? in
            var iterator = follow.items.makeAsyncIterator()
            return try? await iterator.next()
        }.value
        XCTAssertEqual(first?["type"]?.stringValue, "snapshot")
        follow.cancel()
        _ = try await transport.call("session/prompt", .object(["request": .object([
            "requestId": .string("req-page"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])]))
        let messageGetsBeforePage = fake.requests.filter {
            $0.method == "GET" && $0.path == "/api/conversations/c1/messages"
        }.count
        let page = try await transport.call("session/events", .object(["request": .object([
            "address": .object(["kind": .string("session"), "sessionId": .string("c1")]),
            "throughSeq": .number(3),
            "beforeSeq": .number(2),
            "maxMessages": .number(25)
        ])]))
        XCTAssertEqual(page["records"]?.arrayValue?.count, 2)
        let messageGetsAfterPage = fake.requests.filter {
            $0.method == "GET" && $0.path == "/api/conversations/c1/messages"
        }.count
        // prompt 自己也会抓一次 /messages 记录 rpcId；只数 session/events 开始后的新抓取，
        // 确认 prompt 确实让页缓存失效、page 重新拉取，而不依赖总请求数。
        XCTAssertEqual(messageGetsAfterPage, messageGetsBeforePage + 1)
        fake.finishPromptStream()
        await transport.close()
    }

    func testDuplicateDoneRefreshesWithoutResumeAndKeepsRpc() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "done")
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        fake.setSSEError("POST", "/api/chat", MyAILabDuplicateError(
            endpoint: "chat", messageId: 107, state: "done"
        ))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-dup"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let value = try await transport.call("session/prompt", args)
        XCTAssertEqual(value["ok"]?.boolValue, true)
        XCTAssertFalse(fake.requests.contains { $0.method == "GET" && $0.path == "/api/chat/stream/107" })

        let follow = await transport.open("session/follow", .object(["request": .object([
            "address": .object(["kind": .string("session"), "sessionId": .string("c1")]),
            "assistantStream": .bool(true),
            "maxMessages": .number(25)
        ])]))
        let first = await Task { () -> JSONValue? in
            var iterator = follow.items.makeAsyncIterator()
            return try? await iterator.next()
        }.value
        XCTAssertEqual(first?["type"]?.stringValue, "snapshot")
        let rpcIds = first?["records"]?.arrayValue?.compactMap { record -> String? in
            guard record.path("event", "type")?.stringValue == "user/message" else { return nil }
            return record.path("event", "data", "source", "rpcId")?.stringValue
        } ?? []
        XCTAssertEqual(rpcIds, ["req-dup"])
        follow.cancel()
        await transport.close()
    }

    func testDuplicateErrorRefreshesWithoutResume() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "", status: "error")
        ]))
        fake.setResponse("/api/conversations", .array([
            .object(["id": .string("c1"), "title": .string("T")])
        ]))
        fake.setSSEError("POST", "/api/chat", MyAILabDuplicateError(
            endpoint: "chat", messageId: 107, state: "error"
        ))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-err"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let value = try await transport.call("session/prompt", args)
        XCTAssertEqual(value["ok"]?.boolValue, true)
        XCTAssertFalse(fake.requests.contains { $0.method == "GET" && $0.path == "/api/chat/stream/107" })
        await transport.close()
    }

    func testOpenModeProfilePersistenceDecision() {
        let base = "http://192.168.1.20:8080"
        XCTAssertTrue(MyAILabHTTPClient.openModeNeedsSave(
            existingBaseURL: nil, existingCookie: nil, normalizedBaseURL: base
        ))
        XCTAssertTrue(MyAILabHTTPClient.openModeNeedsSave(
            existingBaseURL: base, existingCookie: "abc", normalizedBaseURL: base
        ))
        XCTAssertFalse(MyAILabHTTPClient.openModeNeedsSave(
            existingBaseURL: base, existingCookie: "", normalizedBaseURL: base
        ))
        XCTAssertTrue(MyAILabHTTPClient.openModeNeedsSave(
            existingBaseURL: "http://10.0.0.2:9000", existingCookie: "", normalizedBaseURL: base
        ))
    }

    func testReconcileBufferedDropsRepresentedAndStripsSeed() {
        let rows: [JSONValue] = [
            messageRow(id: 1, role: "user", content: "hi", createdAt: "2026-10-27T12:00:00.000000+00:00"),
            messageRow(id: 2, role: "assistant", content: "abcdefghij", reasoning: "thinking",
                       status: "generating", streamOffset: 4,
                       createdAt: "2026-10-27T12:00:01.000000+00:00")
        ]
        let meta = MyAILabSemantics.snapshot(
            messages: rows,
            toolCalls: [],
            options: MyAILabSnapshotOptions(maxMessages: 25, attemptNumbers: [2: 1])
        )
        let buffered: [MyAILabBufferedItem] = [
            MyAILabBufferedItem(item: MyAILabSemantics.userMessageEvent(
                seq: 0, turn: 1, messageId: nil, text: "hi", images: [], rpcId: "req-1", time: 1
            ), mid: 2),
            MyAILabBufferedItem(item: MyAILabSemantics.eventItem(
                type: "turn/start", seq: 1, time: 1, data: .object(["turn": .number(1)])
            ), mid: 2),
            MyAILabBufferedItem(item: streamFrame(.object([
                "type": .string("start"), "attemptId": .string("m2:1"),
                "turn": .number(1), "step": .number(1), "startedAfterSeq": .number(0)
            ])), mid: 2),
            MyAILabBufferedItem(item: streamFrame(.object([
                "type": .string("chunk"), "attemptId": .string("m2:1"),
                "chunk": .object(["type": .string("text-delta"), "index": .number(0), "text": .string("ab")])
            ])), mid: 2),
            MyAILabBufferedItem(item: streamFrame(.object([
                "type": .string("chunk"), "attemptId": .string("m2:1"),
                "chunk": .object(["type": .string("text-delta"), "index": .number(0), "text": .string("cd")])
            ])), mid: 2),
            MyAILabBufferedItem(item: streamFrame(.object([
                "type": .string("chunk"), "attemptId": .string("m2:1"),
                "chunk": .object(["type": .string("text-delta"), "index": .number(0), "text": .string("ef")])
            ])), mid: 2),
            MyAILabBufferedItem(item: streamFrame(.object([
                "type": .string("chunk"), "attemptId": .string("m2:1"),
                "chunk": .object(["type": .string("reasoning-delta"), "index": .number(1), "text": .string("think")])
            ])), mid: 2),
            MyAILabBufferedItem(item: streamFrame(.object([
                "type": .string("chunk"), "attemptId": .string("m2:1"),
                "chunk": .object(["type": .string("reasoning-delta"), "index": .number(1), "text": .string("ing")])
            ])), mid: 2),
            MyAILabBufferedItem(item: MyAILabSemantics.userMessageEvent(
                seq: 10, turn: 2, messageId: nil, text: "next", images: [], rpcId: "req-2", time: 2
            ), mid: 3),
            MyAILabBufferedItem(item: MyAILabSemantics.eventItem(
                type: "turn/start", seq: 11, time: 2, data: .object(["turn": .number(2)])
            ), mid: 3)
        ]
        let result = MyAILabSemantics.reconcileBuffered(buffered, snapshot: meta, overrides: [:])
        let textChunks = result.items.compactMap { item -> String? in
            guard item["type"]?.stringValue == "assistant-stream",
                  item["frame"]?["chunk"]?["type"]?.stringValue == "text-delta" else { return nil }
            return item["frame"]?["chunk"]?["text"]?.stringValue
        }
        let reasoningChunks = result.items.compactMap { item -> String? in
            guard item["type"]?.stringValue == "assistant-stream",
                  item["frame"]?["chunk"]?["type"]?.stringValue == "reasoning-delta" else { return nil }
            return item["frame"]?["chunk"]?["text"]?.stringValue
        }
        XCTAssertEqual(textChunks, ["ef"])
        // reasoning 列不受 stream_offset 截断：快照已含完整 thinking，缓冲的 reasoning 分片应全部剥离。
        XCTAssertEqual(reasoningChunks, [])
        let events = eventItems(result.items)
        XCTAssertEqual(events.compactMap { $0["type"]?.stringValue }, ["user/message", "turn/start"])
        XCTAssertEqual(events.compactMap { $0["seq"]?.intValue }, [meta.nextSeq, meta.nextSeq + 1])
        XCTAssertEqual(events[0].path("data", "content")?[0]?["text"]?.stringValue, "next")
        XCTAssertEqual(result.nextSeq, meta.nextSeq + 2)
        let snapshotUserRpc = result.snapshot["records"]?.arrayValue?.compactMap { record -> String? in
            guard record.path("event", "type")?.stringValue == "user/message" else { return nil }
            return record.path("event", "data", "source", "rpcId")?.stringValue
        } ?? []
        XCTAssertEqual(snapshotUserRpc, ["req-1"])
    }

    func testReconcileBufferedDropsCompletedAttemptFrames() {
        let rows: [JSONValue] = [
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 2, role: "assistant", content: "done")
        ]
        let meta = MyAILabSemantics.snapshot(
            messages: rows, toolCalls: [], options: MyAILabSnapshotOptions(maxMessages: 25)
        )
        let buffered: [MyAILabBufferedItem] = [
            MyAILabBufferedItem(item: MyAILabSemantics.eventItem(
                type: "assistant/message", seq: 0, time: 1, data: .object([
                    "turn": .number(1), "step": .number(1),
                    "message": .object([
                        "id": .string("m2"), "role": .string("assistant"),
                        "content": .array([.object(["type": .string("text"), "text": .string("done")])])
                    ])
                ])
            ), mid: 2),
            MyAILabBufferedItem(item: MyAILabSemantics.eventItem(
                type: "assistant/attempt", seq: 1, time: 1,
                data: .object(["turn": .number(1), "step": .number(1)])
            ), mid: 2),
            MyAILabBufferedItem(item: streamFrame(.object([
                "type": .string("chunk"), "attemptId": .string("m2:1"),
                "chunk": .object(["type": .string("text-delta"), "index": .number(0), "text": .string("x")])
            ])), mid: 2),
            MyAILabBufferedItem(item: streamFrame(.object([
                "type": .string("end"), "attemptId": .string("m2:1"),
                "outcome": .object(["kind": .string("abandoned")])
            ])), mid: 2),
            MyAILabBufferedItem(item: MyAILabSemantics.eventItem(
                type: "turn/end", seq: 2, time: 1, data: .object([
                    "turn": .number(1), "reason": .object(["kind": .string("completed")])
                ])
            ), mid: 2)
        ]
        let result = MyAILabSemantics.reconcileBuffered(buffered, snapshot: meta, overrides: [:])
        XCTAssertEqual(result.items.count, 1)
        let event = eventItems(result.items).first
        XCTAssertEqual(event?["type"]?.stringValue, "turn/end")
        XCTAssertEqual(event?["seq"]?.intValue, meta.nextSeq)
        XCTAssertEqual(result.nextSeq, meta.nextSeq + 1)
    }

    func testEmitterTerminalStatusCancelsQuestionAndFinishesWithoutDone() {
        let arguments = #"{"questions":[{"id":"q1","question":"选哪种部署方式？","options":[{"label":"A"}]}],"timeout":600}"#
        let emitter = makeEmitter(mid: 108, sessionId: "c1", turn: 1, attemptId: "m108:1", seqStart: 20)
        var items = emitter.announceStart()
        var cancels: [String] = []
        let frames: [MyAILabSSEFrame] = [
            sseFrame(.object(["type": .string("status"), "text": .string("started"), "message_id": .number(108)])),
            sseFrame(.object([
                "type": .string("tool_call"),
                "call_id": .string("call_q7f3"),
                "name": .string("ask_user_question"),
                "arguments": .string(arguments)
            ])),
            sseFrame(.object(["type": .string("question"), "call_id": .string("call_q7f3"), "expires_in_ms": .number(600000)])),
            sseFrame(.object([
                "type": .string("status"),
                "text": .string("模型上游报告失败"),
                "state": .string("failed")
            ]))
        ]
        for frame in frames {
            let output = emitter.consume(frame: frame)
            items.append(contentsOf: output.items)
            cancels.append(contentsOf: output.cancels)
        }
        XCTAssertEqual(cancels, ["call_q7f3"])
        let output = emitter.finishWithoutDone(message: "连接已中断")
        items.append(contentsOf: output.items)
        cancels.append(contentsOf: output.cancels)
        XCTAssertEqual(cancels, ["call_q7f3"])
        XCTAssertTrue(emitter.done)
        let end = eventItems(items).last
        XCTAssertEqual(end?["type"]?.stringValue, "turn/end")
        XCTAssertEqual(end?["data"]?["reason"]?["kind"]?.stringValue, "failed")
        XCTAssertEqual(end?["data"]?["reason"]?["error"]?["message"]?.stringValue, "模型上游报告失败")
    }

    func testPromptFailsBeforeSendingWhenHistoryUnavailable() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setError("/api/conversations/c1/messages", CallError(code: "internal", message: "boom"))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-gate"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        do {
            _ = try await transport.call("session/prompt", args)
            XCTFail("expected CallError")
        } catch let error as CallError {
            XCTAssertTrue(error.message.contains("历史"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertFalse(fake.requests.contains { $0.method == "POST" && $0.path == "/api/chat" })
        await transport.close()
    }

    // MARK: B-229 发送回执与缺失 mid 重试

    /// 服务端已受理后，调用方超时取消也不影响 prompt 成功返回，后台流任务继续工作。
    func testPromptReturnsAcceptedEvenWhenCallerCancelsAfterResponse() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([]))
        fake.setPromptStartFrames(false)
        fake.holdJSON("/api/conversations/c1/messages", onCall: 2)
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-accepted-cancel"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        let call = Task { try await transport.call("session/prompt", args) }
        var accepted = false
        for _ in 0..<200 {
            let messageGets = fake.requests.filter {
                $0.method == "GET" && $0.path == "/api/conversations/c1/messages"
            }.count
            if fake.hasPromptStream, messageGets >= 2 {
                accepted = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(accepted)
        guard accepted else { call.cancel(); return }
        call.cancel()
        fake.releaseJSON("/api/conversations/c1/messages")
        let value = try await call.value
        XCTAssertEqual(value["ok"]?.boolValue, true)

        fake.sendPromptFrame(.object([
            "type": .string("status"), "text": .string("started"), "message_id": .number(107)
        ]))
        fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("hello")]))
        fake.sendPromptFrame(.object([
            "type": .string("done"), "message_id": .number(107), "status": .string("done"),
            "model": .string("m2"), "provider_id": .string("p2")
        ]))
        var model: String?
        for _ in 0..<200 {
            let projections = try await transport.call("session/projections", .object([
                "request": .object(["sessionId": .string("c1")])
            ]))
            model = projections["values"]?["modelSelection"]?["next"]?["model"]?.stringValue
            if model == "m2" { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model, "m2", "调用方取消后后台流任务仍应处理 SSE 帧")
        fake.finishPromptStream()
        await transport.close()
    }

    /// 发送失败后，服务端新增了同文 user 行：发送前基线之外 → 已受理。
    func testPromptAcceptedConfirmsNewUserMessageAgainstBaseline() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hello")
        ]))
        fake.setSSEError("POST", "/api/chat", CallError(code: "internal", message: "timeout"))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-accepted"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hello")])])
        ])])
        do {
            _ = try await transport.call("session/prompt", args)
            XCTFail("expected CallError")
        } catch {
            // 响应丢失，但服务端其实已经受理。
        }
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hello"),
            messageRow(id: 2, role: "user", content: "hello")
        ]))
        let accepted = await transport.promptAccepted(sessionId: "c1", requestId: "req-accepted", text: "hello")
        XCTAssertTrue(accepted)
        await transport.close()
    }

    /// 只有发送前就存在的同文 user 行：不能误判成已受理。
    func testPromptAcceptedRejectsSameTextThatPredatesSend() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hello")
        ]))
        fake.setSSEError("POST", "/api/chat", CallError(code: "internal", message: "timeout"))
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-duplicate-text"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hello")])])
        ])])
        do {
            _ = try await transport.call("session/prompt", args)
            XCTFail("expected CallError")
        } catch {
            // 预期失败。
        }
        let accepted = await transport.promptAccepted(
            sessionId: "c1", requestId: "req-duplicate-text", text: "hello"
        )
        XCTAssertFalse(accepted, "发送前已有的同文消息不能当作本次已受理")
        await transport.close()
    }

    /// 没有发送前基线（这次发送根本没走到 /api/chat）：同文旧消息也不能误判。
    func testPromptAcceptedWithoutBaselineIsFalse() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hello")
        ]))
        let transport = MyAILabTransport(http: fake)
        let accepted = await transport.promptAccepted(
            sessionId: "c1", requestId: "req-never-sent", text: "hello"
        )
        XCTAssertFalse(accepted)
        await transport.close()
    }

    /// 同文新行已被另一次发送认领（rpcOverride）时，本次不能误判。
    func testPromptAcceptedDoesNotClaimAnotherRequestsSameText() async throws {
        let fake = FakeMyAILabHTTP()
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hello")
        ]))
        fake.setPromptStartFrames(false)
        fake.setSSEError("POST", "/api/chat", CallError(code: "internal", message: "timeout"))
        let transport = MyAILabTransport(http: fake)
        let first: JSONValue = .object(["request": .object([
            "requestId": .string("req-first"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hello")])])
        ])])
        do {
            _ = try await transport.call("session/prompt", first)
            XCTFail("expected CallError")
        } catch {
            // 响应丢失；服务端新增了同文行，但这条属于下一次发送。
        }
        fake.setResponse("/api/conversations/c1/messages", .array([
            messageRow(id: 1, role: "user", content: "hello"),
            messageRow(id: 2, role: "user", content: "hello")
        ]))
        fake.clearSSEError("POST", "/api/chat")
        let second: JSONValue = .object(["request": .object([
            "requestId": .string("req-second"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hello")])])
        ])])
        _ = try await transport.call("session/prompt", second)
        let firstAccepted = await transport.promptAccepted(
            sessionId: "c1", requestId: "req-first", text: "hello"
        )
        XCTAssertFalse(firstAccepted)
        let secondAccepted = await transport.promptAccepted(
            sessionId: "c1", requestId: "req-second", text: "hello"
        )
        XCTAssertTrue(secondAccepted)
        fake.finishPromptStream()
        await transport.close()
    }

    /// 首帧缺失时首次快照失败：后续帧按节流重试快照定位，成功即停。
    func testPromptMidSnapshotRetriesOnLaterFramesWithThrottle() async throws {
        let fake = FakeMyAILabHTTP()
        let messagesPath = "/api/conversations/c1/messages"
        fake.setResponse(messagesPath, .array([]))
        fake.setPromptStartFrames(false)
        let transport = MyAILabTransport(http: fake)
        let args: JSONValue = .object(["request": .object([
            "requestId": .string("req-retry-mid"),
            "sessionId": .string("c1"),
            "mode": .string("queue"),
            "content": .array([.object(["type": .string("text"), "text": .string("hi")])])
        ])])
        _ = try await transport.call("session/prompt", args)
        func messageGets() -> Int {
            fake.requests.filter { $0.method == "GET" && $0.path == messagesPath }.count
        }
        let baseline = messageGets()
        fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("he")]))
        var firstAttempt = false
        for _ in 0..<200 {
            if messageGets() >= baseline + 1 {
                firstAttempt = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(firstAttempt, "首个非心跳帧应尝试一次快照定位")
        fake.setResponse(messagesPath, .array([
            messageRow(id: 1, role: "user", content: "hi"),
            messageRow(id: 107, role: "assistant", content: "hello", status: "generating", streamOffset: 3)
        ]))
        for _ in 0..<5 {
            fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("l")]))
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(messageGets(), baseline + 1, "节流窗口内不能每帧都打 /messages")
        try? await Task.sleep(nanoseconds: 500_000_000)
        fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("o")]))
        var retried = false
        for _ in 0..<200 {
            if messageGets() >= baseline + 2 {
                retried = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(retried, "仍缺 mid 时后续帧应节流重试快照定位")
        try? await Task.sleep(nanoseconds: 600_000_000)
        for _ in 0..<3 {
            fake.sendPromptFrame(.object(["type": .string("delta"), "content": .string("!")]))
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(messageGets(), baseline + 2, "定位成功后不再重试快照")
        fake.sendPromptFrame(.object([
            "type": .string("done"), "message_id": .number(107), "status": .string("done")
        ]))
        fake.finishPromptStream()
        await transport.close()
    }
}

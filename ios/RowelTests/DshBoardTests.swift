/// DshBoard 的状态机：主机缓存、子代理归属、作答结果、恢复重启工作区流、
/// 下拉刷新单次尝试/退避、取消与桥代，以及分组缓存。
import XCTest
@testable import Rowel

private struct TestFailure: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// 测试闸门：让第一个工作区流的 open 停在取数中间，等测试重启工作区流后再放行。
private final class OpenGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if entered {
                lock.unlock()
                continuation.resume()
            } else {
                enterWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func enterAndWait() async {
        lock.lock()
        entered = true
        let waiters = enterWaiters
        enterWaiters = []
        let done = released
        lock.unlock()
        for waiter in waiters { waiter.resume() }
        guard !done else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
            } else {
                releaseWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let waiters = releaseWaiters
        releaseWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }
}

/// 测试用传输：call 走可替换的脚本，open 交给 StreamDesk 推流。
private final class FakeBoardTransport: DshBoardTransport, @unchecked Sendable {
    let host: String
    let hostKey: String
    let connectionKind: ConnectionKind
    let desk = StreamDesk()
    private let lock = NSLock()
    private var handler: (String, JSONValue) async throws -> JSONValue
    private var openHandler: ((String, JSONValue) async -> TunnelStream)?
    private var recorded: [String] = []
    private var refreshTotal = 0
    private var stopped = false

    init(
        host: String = "example.test",
        port: Int = 22,
        connectionKind: ConnectionKind = .dsh,
        call: @escaping (String, JSONValue) async throws -> JSONValue = { _, _ in .emptyObject }
    ) {
        self.host = host
        self.hostKey = "\(host):\(port)"
        self.connectionKind = connectionKind
        self.handler = call
    }

    func setHandler(_ next: @escaping (String, JSONValue) async throws -> JSONValue) {
        lock.lock()
        handler = next
        lock.unlock()
    }

    func setOpenHandler(_ next: @escaping (String, JSONValue) async -> TunnelStream) {
        lock.lock()
        openHandler = next
        lock.unlock()
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.count
    }

    var calledEndpoints: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var refreshCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return refreshTotal
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func setStopped(_ value: Bool) {
        lock.lock()
        stopped = value
        lock.unlock()
    }

    func call(_ endpoint: String, _ args: JSONValue) async throws -> JSONValue {
        lock.lock()
        recorded.append(endpoint)
        let current = handler
        lock.unlock()
        return try await current(endpoint, args)
    }

    func open(_ endpoint: String, _ args: JSONValue) async -> TunnelStream {
        lock.lock()
        let handler = openHandler
        lock.unlock()
        if let handler { return await handler(endpoint, args) }
        return desk.open(endpoint, args)
    }

    func refresh(trigger: String) async throws {
        lock.lock()
        refreshTotal += 1
        lock.unlock()
    }
}

final class DshBoardTests: XCTestCase {
    private var fastBackoff: RetryBackoff {
        RetryBackoff(initialDelay: 0.001, multiplier: 1, maximumDelay: 0.001, jitterFraction: 0)
    }

    override func setUp() {
        super.setUp()
        BoardCache.flush()
        BoardCache.clear()
        SnapshotCache.clear()
    }

    override func tearDown() {
        BoardCache.flush()
        BoardCache.clear()
        SnapshotCache.clear()
        super.tearDown()
    }

    private func sessionJSON(
        _ id: String,
        title: String? = nil,
        cwd: String? = nil,
        updatedAt: Double = 1_000,
        origin: String? = nil,
        parent: String? = nil,
        blank: Bool = false,
        running: Bool = false,
        titlePending: Bool = false,
        subagentMode: String? = nil
    ) -> JSONValue {
        var fields: [String: JSONValue] = [
            "sessionId": .string(id),
            "updatedAt": .number(updatedAt),
            "running": .bool(running),
            "blank": .bool(blank),
        ]
        var values: [String: JSONValue] = [:]
        if let title { values["title"] = .string(title) }
        if titlePending { values["titlePending"] = .bool(true) }
        if let subagentMode { values["subagent"] = .object(["mode": .string(subagentMode)]) }
        if !values.isEmpty { fields["projections"] = .object(["values": .object(values)]) }
        if let cwd { fields["cwd"] = .string(cwd) }
        if let origin { fields["origin"] = .string(origin) }
        if let parent { fields["parentSessionId"] = .string(parent) }
        return .object(fields)
    }

    private func workspaceJSON(
        _ id: String,
        title: String,
        path: String? = nil,
        sessionIds: [String] = []
    ) -> JSONValue {
        var fields: [String: JSONValue] = [
            "workspaceId": .string(id),
            "title": .string(title),
            "sessionIds": .array(sessionIds.map(JSONValue.string)),
            "createdAt": .number(1_700_000_000_000),
        ]
        if let path { fields["path"] = .string(path) }
        return .object(fields)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if !condition() {
            XCTFail("timed out waiting for condition")
        }
    }

    // MARK: - Cache host scoping

    @MainActor
    func testBoardLoadsCacheOnlyForItsHost() async {
        BoardCache.saveSessions(.object(["items": .array([sessionJSON("s-a")])]), host: "a.test:22")
        BoardCache.saveSessions(.object(["items": .array([sessionJSON("s-b")])]), host: "b.test:22")
        BoardCache.saveWorkspaces(.object(["items": .array([workspaceJSON("w-a", title: "WA")])]), host: "a.test:22")
        BoardCache.saveWorkspaces(.object(["items": .array([workspaceJSON("w-b", title: "WB")])]), host: "b.test:22")
        BoardCache.flush()

        let boardA = DshBoard(transport: FakeBoardTransport(host: "a.test", port: 22), listBackoff: fastBackoff)
        let boardB = DshBoard(transport: FakeBoardTransport(host: "b.test", port: 22), listBackoff: fastBackoff)
        XCTAssertEqual(boardA.sessions.map(\.id), ["s-a"])
        XCTAssertEqual(boardA.workspaces.map(\.id), ["w-a"])
        XCTAssertEqual(boardB.sessions.map(\.id), ["s-b"])
        XCTAssertEqual(boardB.workspaces.map(\.id), ["w-b"])
    }

    @MainActor
    func testTitlePendingKeepsPollingUntilTitleArrives() async {
        let calls = LockedCounter()
        let fake = FakeBoardTransport()
        let pending = sessionJSON("s-title", title: "新对话", titlePending: true)
        let final = sessionJSON("s-title", title: "Generated title")
        fake.setHandler { endpoint, _ in
            guard endpoint == "session/list" else { return .emptyObject }
            if calls.increment() == 1 {
                return .object(["items": .array([pending])])
            }
            return .object(["items": .array([final])])
        }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        await board.load()
        XCTAssertEqual(board.sessions.first?.titlePending, true)
        await waitUntil(timeout: 4) {
            board.sessions.first?.title == "Generated title"
        }
        XCTAssertEqual(board.sessions.first?.titlePending, false)
    }

    // MARK: - Subagent ownership

    @MainActor
    func testForkIsNotTreatedAsASubagent() async {
        let sessions = [
            sessionJSON("P", title: "Parent"),
            sessionJSON("F", title: "Fork", parent: "P"),
            sessionJSON("S", title: "Sub", origin: "subagent", parent: "P"),
            sessionJSON("SS", title: "SubSub", origin: "subagent", parent: "S"),
            sessionJSON("FS", title: "ForkSub", origin: "subagent", parent: "F"),
        ]
        let fake = FakeBoardTransport()
        fake.setHandler { endpoint, _ in
            guard endpoint == "session/list" else { return .emptyObject }
            return .object(["items": .array(sessions)])
        }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        await board.load()

        XCTAssertEqual(board.children(of: "P").map(\.id), ["S"], "fork 有 parentSessionId 但不是子代理")
        XCTAssertEqual(board.children(of: "F").map(\.id), ["FS"])
        XCTAssertEqual(board.children(of: "S").map(\.id), ["SS"])

        board.startEvents()
        await waitUntil { fake.desk.count("$events") == 1 }
        fake.desk.send("$events", .object(["type": .string("ready"), "clientId": .string("c1")]))
        func waterfall(_ eventId: String, agent: String) -> JSONValue {
            .object([
                "type": .string("waterfall"),
                "eventId": .string(eventId),
                "agentId": .string(agent),
                "event": .string("approval/request"),
                "request": .object([
                    "callId": .string("call-\(eventId)"),
                    "toolName": .string("bash"),
                    "displayReason": .object(["en": .string("why")]),
                ]),
            ])
        }
        fake.desk.send("$events", waterfall("f1", agent: "F"))
        fake.desk.send("$events", waterfall("ss1", agent: "SS"))
        fake.desk.send("$events", waterfall("fs1", agent: "FS"))
        await waitUntil { board.pending.count == 3 }

        XCTAssertEqual(board.pending.first { $0.id == "f1" }?.sessionId, "F")
        XCTAssertEqual(board.pending.first { $0.id == "ss1" }?.sessionId, "P")
        XCTAssertEqual(board.pending.first { $0.id == "fs1" }?.sessionId, "F")
        board.stopEvents()
        fake.desk.disconnectAll()
    }

    @MainActor
    func testHarnessSubagentsDoesNotCountForksAsChildren() async throws {
        let fake = FakeBoardTransport()
        let sessions = [
            sessionJSON("C1", title: "Child 1", updatedAt: 1_000, origin: "subagent", parent: "P", running: true),
            sessionJSON("C2", title: "Child 2", updatedAt: 2_000, origin: "subagent", parent: "P"),
            sessionJSON("SC2", title: "Sub child", updatedAt: 3_000, origin: "subagent", parent: "C2"),
            sessionJSON("F", title: "Fork off C1", updatedAt: 4_000, parent: "C1"),
        ]
        fake.setHandler { endpoint, _ in
            switch endpoint {
            case "session/projections":
                return .object(["values": .object(["subagentCatalog": .array([
                    .object(["id": .string("C1"), "mode": .string("continuable"), "label": .string("one"), "name": .string("one-name")]),
                    .object(["id": .string("C2"), "mode": .string("one-shot"), "label": .string("two")]),
                ])])])
            case "session/list":
                return .object(["items": .array(sessions)])
            default:
                return .emptyObject
            }
        }
        let result = try await Harness(transport: fake).subagents(parentSessionId: "P")
        XCTAssertTrue(result.available)
        XCTAssertEqual(result.children.map(\.id), ["C1", "C2"])
        let c1 = result.children.first { $0.id == "C1" }
        let c2 = result.children.first { $0.id == "C2" }
        XCTAssertEqual(c1?.running, true)
        XCTAssertEqual(c2?.running, false)
        XCTAssertEqual(c1?.hasChildren, false, "fork 有 parentSessionId 但不是 C1 的子代理")
        XCTAssertEqual(c2?.hasChildren, true)
        XCTAssertEqual(c1?.name, "one-name")
        XCTAssertEqual(c1?.displayLabel, "one")
    }

    @MainActor
    func testSubagentNamePrefersLabelThenNameAndFallsBackToMode() throws {
        let both = try XCTUnwrap(SubagentChild(
            catalog: .object([
                "id": .string("c1"), "mode": .string("continuable"),
                "label": .string("Label"), "name": .string("Name"),
            ]),
            running: false,
            hasChildren: false
        ))
        XCTAssertEqual(both.label, "Label")
        XCTAssertEqual(both.name, "Name")
        XCTAssertEqual(both.displayLabel, "Label")

        let named = try XCTUnwrap(SubagentChild(
            catalog: .object([
                "id": .string("c2"), "mode": .string("continuable"),
                "label": .string("  "), "name": .string("Name"),
            ]),
            running: false,
            hasChildren: false
        ))
        XCTAssertEqual(named.displayLabel, "Name", "a blank label falls through to the dsh 0.4 name")

        let modeOnly = try XCTUnwrap(SubagentChild(
            catalog: .object(["id": .string("c3"), "mode": .string("continuable")]),
            running: false,
            hasChildren: false
        ))
        XCTAssertEqual(modeOnly.displayLabel, "Subagent")

        let oneShot = try XCTUnwrap(SubagentChild(
            catalog: .object(["id": .string("c4"), "mode": .string("one-shot")]),
            running: false,
            hasChildren: false
        ))
        XCTAssertEqual(oneShot.displayLabel, "One-shot task")
    }

    @MainActor
    func testSubagentRowsUseCatalogNamesAndJoinBoardSessions() async {
        let fake = FakeBoardTransport()
        let sessions = [
            sessionJSON("C1", cwd: "/work/project", updatedAt: 1_000, origin: "subagent", parent: "P", running: true, subagentMode: "continuable"),
            sessionJSON("C2", cwd: "/work/project", updatedAt: 2_000, origin: "subagent", parent: "P", subagentMode: "one-shot"),
        ]
        fake.setHandler { endpoint, _ in
            guard endpoint == "session/list" else { return .emptyObject }
            return .object(["items": .array(sessions)])
        }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        await board.load()

        let catalog: [SubagentChild] = [
            SubagentChild(
                catalog: .object(["id": .string("C1"), "mode": .string("continuable"), "label": .string("Explore repo")]),
                running: false, hasChildren: false
            ),
            SubagentChild(
                catalog: .object(["id": .string("C2"), "mode": .string("one-shot"), "name": .string("Check tests")]),
                running: true, hasChildren: false
            ),
            SubagentChild(
                catalog: .object(["id": .string("C3"), "mode": .string("one-shot")]),
                running: true, hasChildren: false
            ),
        ].compactMap { $0 }

        let rows = board.subagentRows(catalog: catalog, parentId: "P")
        XCTAssertEqual(rows.map(\.id), ["C1", "C2", "C3"])
        XCTAssertEqual(rows[0].displayName, "Explore repo", "catalog label wins over the cwd folder name")
        XCTAssertEqual(rows[0].session?.id, "C1")
        XCTAssertEqual(rows[0].running, true, "running comes from the board session row")
        XCTAssertEqual(rows[0].updatedAt, Date(timeIntervalSince1970: 1))
        XCTAssertNotEqual(rows[0].displayName, "project")
        XCTAssertEqual(rows[1].displayName, "Check tests")
        XCTAssertNil(rows[2].session, "catalog entry without a session row is still shown")
        XCTAssertEqual(rows[2].running, true, "fallback running comes from the catalog side")
        XCTAssertNil(rows[2].updatedAt)

        let fallback = board.subagentRows(catalog: nil, parentId: "P")
        XCTAssertEqual(fallback.map(\.id), ["C2", "C1"])
        XCTAssertEqual(fallback.map(\.displayName), ["One-shot task", "Subagent"], "board-only rows use mode text, never cwd")
    }

    @MainActor
    func testLiveStateQueriesOnlyDSHAndIgnoresFailure() async {
        let fake = FakeBoardTransport()
        fake.setHandler { endpoint, args in
            guard endpoint == "session/state" else { return .emptyObject }
            XCTAssertEqual(args.path("request", "sessionId")?.stringValue, "s1")
            return .object(["active": .bool(true), "running": .bool(true)])
        }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        let state = await board.liveState(sessionId: "s1")
        XCTAssertEqual(state, SessionLiveState(active: true, running: true))
        XCTAssertEqual(fake.calledEndpoints, ["session/state"])

        let other = FakeBoardTransport(connectionKind: .myAILab)
        let otherBoard = DshBoard(transport: other, listBackoff: fastBackoff)
        let skipped = await otherBoard.liveState(sessionId: "s1")
        XCTAssertNil(skipped)
        XCTAssertTrue(other.calledEndpoints.isEmpty, "myAILab has no session/state")

        let failing = FakeBoardTransport()
        failing.setHandler { _, _ in throw TestFailure("offline") }
        let failingBoard = DshBoard(transport: failing, listBackoff: fastBackoff)
        let missing = await failingBoard.liveState(sessionId: "s1")
        XCTAssertNil(missing, "state lookup failures are ignored")
    }

    // MARK: - Answer result

    @MainActor
    func testAnswerReturnsBoolAndKeepsFailedRequest() async {
        let fake = FakeBoardTransport()
        fake.setHandler { endpoint, _ in
            if endpoint == "$events/result" { return .object(["ok": .bool(true)]) }
            return .emptyObject
        }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        board.startEvents()
        await waitUntil { fake.desk.count("$events") == 1 }
        fake.desk.send("$events", .object(["type": .string("ready"), "clientId": .string("c1")]))
        func approvalWaterfall(_ eventId: String) -> JSONValue {
            .object([
                "type": .string("waterfall"),
                "eventId": .string(eventId),
                "agentId": .string("s1"),
                "event": .string("approval/request"),
                "request": .object(["callId": .string("call1"), "toolName": .string("bash")]),
            ])
        }
        func questionWaterfall(_ eventId: String) -> JSONValue {
            .object([
                "type": .string("waterfall"),
                "eventId": .string(eventId),
                "agentId": .string("s1"),
                "event": .string("user-questions/request"),
                "request": .object(["questions": .array([
                    .object([
                        "id": .string("qi1"),
                        "question": .string("Pick"),
                        "options": .array([.object(["label": .string("A")])]),
                    ]),
                ])]),
            ])
        }
        fake.desk.send("$events", approvalWaterfall("ap1"))
        fake.desk.send("$events", questionWaterfall("q1"))
        await waitUntil { board.pending.count == 1 && board.questions.count == 1 }
        guard let approval = board.pending.first, let question = board.questions.first else {
            return XCTFail("requests did not land")
        }
        let approvalResult = await board.answer(approval, allow: true)
        let questionResult = await board.answer(question, answers: ["qi1": QuestionAnswer(selected: ["A"])])
        XCTAssertTrue(approvalResult)
        XCTAssertTrue(questionResult)
        XCTAssertTrue(board.pending.isEmpty)
        XCTAssertTrue(board.questions.isEmpty)

        fake.setHandler { endpoint, _ in
            if endpoint == "$events/result" { throw TestFailure("answer failed") }
            return .emptyObject
        }
        fake.desk.send("$events", approvalWaterfall("ap2"))
        fake.desk.send("$events", questionWaterfall("q2"))
        await waitUntil { board.pending.count == 1 && board.questions.count == 1 }
        guard let failedApproval = board.pending.first, let failedQuestion = board.questions.first else {
            return XCTFail("requests did not land")
        }
        let approvalFailure = await board.answer(failedApproval, allow: false)
        XCTAssertFalse(approvalFailure)
        XCTAssertEqual(board.pending.count, 1, "失败时请求留在 pending 以便重试")
        XCTAssertEqual(board.errorText, "answer failed")
        let questionFailure = await board.answer(failedQuestion, answers: [:])
        XCTAssertFalse(questionFailure)
        XCTAssertEqual(board.questions.count, 1)
        board.stopEvents()
        fake.desk.disconnectAll()
    }

    // MARK: - Recovery

    @MainActor
    func testTransportRecoveryRestartsWorkspaceFollow() async {
        let fake = FakeBoardTransport()
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        board.startWorkspaces()
        await waitUntil { fake.desk.count("workspace/follow") == 1 }
        fake.desk.send("workspace/follow", .object([
            "type": .string("baseline"),
            "value": .object([
                "items": .array([workspaceJSON("w1", title: "Old")]),
                "archivedSessionIds": .array([.string("old-archived")]),
                "pinnedSessionIds": .array([]),
            ]),
        ]))
        await waitUntil { board.workspaces.map(\.id) == ["w1"] && board.archived.contains("old-archived") }

        fake.desk.fail("workspace/follow", code: "disconnected")
        try? await Task.sleep(for: .milliseconds(20))
        NotificationCenter.default.post(name: .dshTransportRecovered, object: nil)
        await waitUntil { fake.desk.count("workspace/follow") == 2 }
        fake.desk.send("workspace/follow", .object([
            "type": .string("baseline"),
            "value": .object([
                "items": .array([workspaceJSON("w2", title: "New")]),
                "archivedSessionIds": .array([.string("new-archived")]),
                "pinnedSessionIds": .array([]),
            ]),
        ]))
        await waitUntil { board.workspaces.map(\.id) == ["w2"] && board.archived.contains("new-archived") }
        XCTAssertFalse(board.archived.contains("old-archived"))
        board.stopEvents()
        fake.desk.disconnectAll()
    }

    @MainActor
    func testStaleWorkspacePumpBaselineIsIgnoredAfterRestart() async {
        // 进页时先有缓存里的归档集；重启工作区流时旧泵被取消，
        // 它拿到的“空归档”baseline 不能再把归档集清空（否则主列表会闪出归档会话）。
        BoardCache.saveWorkspaces(.object([
            "items": .array([]),
            "archivedSessionIds": .array([.string("old-archived")]),
            "pinnedSessionIds": .array([]),
        ]), host: "example.test:22")
        BoardCache.flush()

        let fake = FakeBoardTransport()
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        XCTAssertTrue(board.archived.contains("old-archived"))

        let gate = OpenGate()
        let opens = LockedCounter()
        fake.setOpenHandler { endpoint, args in
            guard endpoint == "workspace/follow" else { return fake.desk.open(endpoint, args) }
            if opens.increment() == 1 {
                await gate.enterAndWait()
                var continuation: AsyncThrowingStream<JSONValue, Error>.Continuation!
                let items = AsyncThrowingStream<JSONValue, Error>(bufferingPolicy: .unbounded) { continuation = $0 }
                continuation.yield(.object([
                    "type": .string("baseline"),
                    "value": .object([
                        "items": .array([]),
                        "archivedSessionIds": .array([]),
                        "pinnedSessionIds": .array([]),
                    ]),
                ]))
                let stale = continuation
                return TunnelStream(sid: "stale", items: items, cancel: { stale?.finish() })
            }
            // 新泵这轮没有 baseline：只验证旧泵的帧被丢弃，不会被随后到达的数据“纠正”。
            let finished = AsyncThrowingStream<JSONValue, Error> { $0.finish() }
            return TunnelStream(sid: "fresh", items: finished, cancel: {})
        }

        board.startWorkspaces()
        await gate.waitUntilEntered()
        board.restartWorkspaces()
        gate.release()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(board.archived.contains("old-archived"), "过期工作区流的空归档 baseline 不应生效")
        XCTAssertEqual(board.workspaces.count, 0)
        board.stopEvents()
    }

    // MARK: - Archive clears reading memory

    @MainActor
    private func seedReadingMemory(sessionId: String, host: String) {
        ConversationPositionStore.save(
            ConversationPosition(topId: "", rowId: "u1", rowOffsetY: 12, offsetY: 130, atBottom: false, savedAt: Date()),
            sessionId: sessionId,
            host: host
        )
        let kept = Conversation(sessionId: sessionId)
        kept.showPending(text: "kept", id: "req-1")
        ConversationWindowStore.shared.put(host: host, sessionId: sessionId, conversation: kept)
    }

    /// 工作区 baseline 里已归档的会话：位置记录与内存窗口都清掉，未归档的不动。
    @MainActor
    func testArchivedBaselineForgetsPositionAndKeptWindow() async {
        ConversationWindowStore.shared.removeAll()
        let fake = FakeBoardTransport()
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        seedReadingMemory(sessionId: "archived-1", host: fake.hostKey)
        seedReadingMemory(sessionId: "active-1", host: fake.hostKey)
        board.startWorkspaces()
        await waitUntil { fake.desk.count("workspace/follow") == 1 }
        fake.desk.send("workspace/follow", .object([
            "type": .string("baseline"),
            "value": .object([
                "items": .array([]),
                "archivedSessionIds": .array([.string("archived-1")]),
                "pinnedSessionIds": .array([]),
            ]),
        ]))
        await waitUntil { board.archived.contains("archived-1") }

        XCTAssertNil(ConversationPositionStore.load(sessionId: "archived-1", host: fake.hostKey))
        XCTAssertNil(ConversationWindowStore.shared.take(host: fake.hostKey, sessionId: "archived-1"))
        XCTAssertNotNil(ConversationPositionStore.load(sessionId: "active-1", host: fake.hostKey))
        XCTAssertNotNil(ConversationWindowStore.shared.take(host: fake.hostKey, sessionId: "active-1"))
        ConversationPositionStore.remove(sessionId: "active-1", host: fake.hostKey)
        board.stopEvents()
        fake.desk.disconnectAll()
    }

    /// 启动缓存的归档集可能已经过期（会话在别处取消归档）：init 不拿它清位置，
    /// 等机器真的报告「新增归档」才清。
    @MainActor
    func testCachedArchivedSetDoesNotForgetReadingMemoryAtInit() {
        ConversationWindowStore.shared.removeAll()
        let fake = FakeBoardTransport()
        BoardCache.saveWorkspaces(.object([
            "items": .array([]),
            "archivedSessionIds": .array([.string("cached-archived")]),
            "pinnedSessionIds": .array([]),
        ]), host: fake.hostKey)
        BoardCache.flush()
        seedReadingMemory(sessionId: "cached-archived", host: fake.hostKey)

        _ = DshBoard(transport: fake, listBackoff: fastBackoff)

        XCTAssertNotNil(ConversationPositionStore.load(sessionId: "cached-archived", host: fake.hostKey))
        XCTAssertNotNil(ConversationWindowStore.shared.take(host: fake.hostKey, sessionId: "cached-archived"))
        ConversationPositionStore.remove(sessionId: "cached-archived", host: fake.hostKey)
        ConversationWindowStore.shared.removeAll()
    }

    /// 增量 archived 帧同样清掉那一条的阅读记忆。
    @MainActor
    func testArchivedFrameForgetsPositionAndKeptWindow() async {
        ConversationWindowStore.shared.removeAll()
        let fake = FakeBoardTransport()
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        board.startWorkspaces()
        await waitUntil { fake.desk.count("workspace/follow") == 1 }
        fake.desk.send("workspace/follow", .object([
            "type": .string("baseline"),
            "value": .object([
                "items": .array([]),
                "archivedSessionIds": .array([]),
                "pinnedSessionIds": .array([]),
            ]),
        ]))
        seedReadingMemory(sessionId: "archived-2", host: fake.hostKey)
        fake.desk.send("workspace/follow", .object([
            "type": .string("archived"),
            "archivedSessionIds": .array([.string("archived-2")]),
        ]))
        await waitUntil { board.archived.contains("archived-2") }

        XCTAssertNil(ConversationPositionStore.load(sessionId: "archived-2", host: fake.hostKey))
        XCTAssertNil(ConversationWindowStore.shared.take(host: fake.hostKey, sessionId: "archived-2"))
        board.stopEvents()
        fake.desk.disconnectAll()
    }

    /// 本机归档成功之后同样清掉：取消归档也不恢复旧位置，再进入按最新内容从头。
    @MainActor
    func testArchivingASessionForgetsItsReadingMemory() async {
        ConversationWindowStore.shared.removeAll()
        let fake = FakeBoardTransport()
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        seedReadingMemory(sessionId: "archived-3", host: fake.hostKey)

        await board.archive("archived-3")

        XCTAssertTrue(board.archived.contains("archived-3"))
        XCTAssertNil(ConversationPositionStore.load(sessionId: "archived-3", host: fake.hostKey))
        XCTAssertNil(ConversationWindowStore.shared.take(host: fake.hostKey, sessionId: "archived-3"))
    }

    @MainActor
    func testDegradedNotificationSetsLinkStateAndRecoveredClearsIt() async {
        let fake = FakeBoardTransport()
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        XCTAssertEqual(board.link, .ok)

        NotificationCenter.default.post(name: .dshTransportDegraded, object: nil)
        await waitUntil { board.link == .degraded }
        XCTAssertEqual(board.link, .degraded)

        NotificationCenter.default.post(name: .dshTransportRecovered, object: nil)
        await waitUntil { board.link == .ok }
        XCTAssertEqual(board.link, .ok)
        await waitUntil { fake.desk.count("workspace/follow") == 1 && fake.desk.count("$events") == 1 }
        board.stopEvents()
        fake.desk.disconnectAll()
    }

    @MainActor
    func testStoppedTransportStopsLoadWithoutCallingOrRetrying() async {
        let fake = FakeBoardTransport()
        fake.setStopped(true)
        let slowBackoff = RetryBackoff(initialDelay: 30, multiplier: 1, maximumDelay: 30, jitterFraction: 0)
        let board = DshBoard(transport: fake, listBackoff: slowBackoff)
        let started = Date()
        await board.load(userInitiated: true)
        XCTAssertEqual(fake.callCount, 0, "已停止的传输不再发 session/list")
        XCTAssertEqual(fake.refreshCount, 0)
        XCTAssertFalse(board.loading)
        XCTAssertNil(board.refreshedAt)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)

        // 第一次调用在途时传输被停止：失败后直接返回，不进入退避重试/错误上报。
        let second = FakeBoardTransport()
        second.setHandler { _, _ in
            second.setStopped(true)
            throw TestFailure("stopped mid-call")
        }
        let stoppedBoard = DshBoard(transport: second, listBackoff: slowBackoff)
        let stoppedAt = Date()
        await stoppedBoard.load()
        XCTAssertEqual(second.callCount, 1)
        XCTAssertEqual(second.refreshCount, 0)
        XCTAssertFalse(stoppedBoard.loading)
        XCTAssertNil(stoppedBoard.errorText)
        XCTAssertLessThan(Date().timeIntervalSince(stoppedAt), 2)
    }

    // MARK: - userInitiated load and backoff

    @MainActor
    func testUserInitiatedLoadTriesOnceAndReportsImmediately() async {
        let fake = FakeBoardTransport()
        fake.setHandler { _, _ in throw TestFailure("offline") }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        let started = Date()
        await board.load(userInitiated: true)
        XCTAssertEqual(fake.callCount, 1, "下拉刷新只尝试一次，不再跑满 8 次退避重试")
        XCTAssertEqual(board.errorText, "offline")
        XCTAssertFalse(board.loading)
        XCTAssertNil(board.refreshedAt)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)

        let fresh = JSONValue.object(["items": .array([sessionJSON("s1")])])
        fake.setHandler { endpoint, _ in
            guard endpoint == "session/list" else { return .emptyObject }
            return fresh
        }
        await board.load(userInitiated: true)
        XCTAssertEqual(board.sessions.map(\.id), ["s1"])
        XCTAssertNil(board.errorText)
        XCTAssertEqual(fake.callCount, 2)
    }

    @MainActor
    func testUserInitiatedLoadResetsBackoffWindowWithoutWaiting() async {
        let fake = FakeBoardTransport()
        fake.setHandler { _, _ in throw TestFailure("offline") }
        let slowBackoff = RetryBackoff(initialDelay: 30, multiplier: 1, maximumDelay: 30, jitterFraction: 0)
        let board = DshBoard(transport: fake, listBackoff: slowBackoff)
        await board.load(userInitiated: true)
        XCTAssertEqual(fake.callCount, 1)
        XCTAssertEqual(board.errorText, "offline")

        let fresh = JSONValue.object(["items": .array([sessionJSON("s1")])])
        fake.setHandler { endpoint, _ in
            guard endpoint == "session/list" else { return .emptyObject }
            return fresh
        }
        let started = Date()
        await board.load(userInitiated: true)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "主动刷新不该被 30 秒退避窗口挡住")
        XCTAssertEqual(board.sessions.map(\.id), ["s1"])
        XCTAssertNil(board.errorText)
        XCTAssertEqual(fake.callCount, 2)
    }

    @MainActor
    func testNonUserInitiatedLoadRetriesWithBackoff() async {
        let fake = FakeBoardTransport()
        fake.setHandler { _, _ in throw TestFailure("still offline") }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        await board.load()
        XCTAssertEqual(fake.callCount, 8, "后台 load 最多 8 次尝试")
        XCTAssertEqual(board.errorText, "still offline")
        XCTAssertFalse(board.loading)

        fake.setHandler { endpoint, _ in
            guard endpoint == "session/list" else { return .emptyObject }
            return .object(["items": .array([self.sessionJSON("s1")])])
        }
        await board.load()
        XCTAssertEqual(fake.callCount, 9)
        XCTAssertEqual(board.sessions.map(\.id), ["s1"])
        XCTAssertNil(board.errorText)
    }

    @MainActor
    func testUserInitiatedLoadCancelsInFlightLoadAndDropsStaleResult() async {
        let fake = FakeBoardTransport()
        let counter = LockedCounter()
        let stale = JSONValue.object(["items": .array([sessionJSON("stale")])])
        let fresh = JSONValue.object(["items": .array([sessionJSON("fresh")])])
        fake.setHandler { endpoint, _ in
            guard endpoint == "session/list" else { return .emptyObject }
            let callNumber = counter.increment()
            if callNumber == 1 {
                try await Task.sleep(nanoseconds: 60_000_000_000)
                return stale
            }
            return fresh
        }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        let old = Task { @MainActor in await board.load() }
        await waitUntil { counter.value >= 1 }
        XCTAssertEqual(counter.value, 1)

        let replacement = Task { @MainActor in await board.load(userInitiated: true) }
        await replacement.value
        await old.value
        XCTAssertEqual(board.sessions.map(\.id), ["fresh"], "被取消的旧任务结果不能回写")
        XCTAssertNil(board.errorText)
        XCTAssertFalse(board.loading)
        XCTAssertEqual(fake.callCount, 2)

        // 旧任务句柄已被清掉，下一次普通 load 不会被挡住。
        await board.load()
        XCTAssertEqual(fake.callCount, 3)
        XCTAssertEqual(board.sessions.map(\.id), ["fresh"])
    }

    // MARK: - Groups

    @MainActor
    func testGroupsUseLedgerThenCwdAndCacheInvalidates() async {
        let fake = FakeBoardTransport()
        let sessions = [
            sessionJSON("s1", title: "S1", cwd: "/work", updatedAt: 3_000),
            sessionJSON("s2", title: "S2", cwd: "/work", updatedAt: 4_000),
            sessionJSON("s3", title: "S3", cwd: "/work", updatedAt: 5_000),
            sessionJSON("s4", title: "S4", cwd: "/work", updatedAt: 6_000),
            sessionJSON("s5", title: "S5", cwd: "/else", updatedAt: 1_000),
            sessionJSON("s6", title: "S6", cwd: "/work", updatedAt: 3_500, blank: true),
            sessionJSON("s7", title: "S7", cwd: "/work/child", updatedAt: 2_000),
        ]
        let list = JSONValue.object(["items": .array(sessions)])
        fake.setHandler { endpoint, _ in
            guard endpoint == "session/list" else { return .emptyObject }
            return list
        }
        let board = DshBoard(transport: fake, listBackoff: fastBackoff)
        await board.load()
        board.startWorkspaces()
        await waitUntil { fake.desk.count("workspace/follow") == 1 }
        fake.desk.send("workspace/follow", .object([
            "type": .string("baseline"),
            "value": .object([
                "items": .array([workspaceJSON("w1", title: "Work", path: "/work", sessionIds: ["s1"])]),
                "archivedSessionIds": .array([.string("s4")]),
                "pinnedSessionIds": .array([.string("s3")]),
            ]),
        ]))
        await waitUntil { board.workspaces.count == 1 }

        let first = board.groups
        XCTAssertEqual(first.map(\.id), ["w1", "rowel.ungrouped"])
        XCTAssertEqual(first[0].sessions.map(\.id), ["s1", "s2"], "ledger 顺序在前，cwd 归入的按时间排")
        XCTAssertEqual(first[1].sessions.map(\.id), ["s7", "s5"], "未分组按最近活动排")
        XCTAssertEqual(board.groups, first)

        board.applyTitle("S1 renamed", to: "s1")
        XCTAssertEqual(board.groups[0].sessions.first?.title, "S1 renamed")
        XCTAssertEqual(board.groups[0].sessions.map(\.id), ["s1", "s2"], "空白会话不进列表")

        fake.desk.send("workspace/follow", .object([
            "type": .string("archived"),
            "archivedSessionIds": .array([.string("s4"), .string("s2")]),
        ]))
        await waitUntil { board.archived.contains("s2") }
        XCTAssertEqual(board.groups[0].sessions.map(\.id), ["s1"])
        board.stopEvents()
        fake.desk.disconnectAll()
    }
}

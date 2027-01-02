/// Draft cache and the execution layer around the sync decision machine.
///
/// The core decision table has its own shared fixture checklist; these tests are
/// about what the phone does around it: keeping 60 KiB drafts intact on disk,
/// dropping the pre-v2 key once a v2 record exists, remembering a pending clear
/// across a relaunch, and serialising reads/writes against a transport that can
/// answer out of order.

import Foundation
import XCTest
@testable import Rowel

private struct DraftTestError: Error {}

/// A draft transport driven step by step: every call stays suspended until the
/// test answers that exact request id, so overlapping requests can be reordered
/// deliberately.
private final class ScriptedDraftCaller: DraftCaller, @unchecked Sendable {
    struct Request: Sendable {
        let id: Int
        let endpoint: String
        let args: JSONValue
    }

    private let lock = NSLock()
    private var nextId = 0
    private var recorded: [Request] = []
    private var waiters: [Int: CheckedContinuation<JSONValue, Error>] = [:]

    func call(_ endpoint: String, _ args: JSONValue) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let id = nextId
            nextId += 1
            recorded.append(Request(id: id, endpoint: endpoint, args: args))
            waiters[id] = continuation
            lock.unlock()
        }
    }

    func requests(_ endpoint: String) -> [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.filter { $0.endpoint == endpoint }
    }

    func requestCount(_ endpoint: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.filter { $0.endpoint == endpoint }.count
    }

    func respond(_ id: Int, text: String, updatedAt: Int) {
        let value = JSONValue.object([
            "text": .string(text),
            "updatedAt": .number(Double(updatedAt)),
        ])
        lock.lock()
        let waiter = waiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(returning: value)
    }

    func fail(_ id: Int) {
        lock.lock()
        let waiter = waiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(throwing: DraftTestError())
    }
}

@MainActor
final class DraftStoreTests: XCTestCase {
    private func identifiers() -> (session: String, host: String) {
        ("draft-test-" + UUID().uuidString, "test-host:1")
    }

    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 2,
        until condition: @escaping @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("等待超时：\(what)")
    }

    // MARK: - Local cache

    func testDraftStoreKeepsEverythingWithinSixtyKiB() {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }

        let exact = String(repeating: "a", count: DraftStore.limit)
        DraftStore.save(
            DraftRecord(text: exact, base: 1, syncedText: exact,
                        conflictText: nil, conflictUpdatedAt: nil, dirty: false),
            for: ids.session, host: ids.host
        )
        XCTAssertEqual(DraftStore.record(for: ids.session, host: ids.host)?.text, exact)

        // Drafts between 20,000 and 60 KiB are kept whole.
        let mid = String(repeating: "b", count: 30_000)
        DraftStore.save(
            DraftRecord(text: mid, base: 2, syncedText: mid,
                        conflictText: nil, conflictUpdatedAt: nil, dirty: false),
            for: ids.session, host: ids.host
        )
        XCTAssertEqual(DraftStore.record(for: ids.session, host: ids.host)?.text, mid)

        // The cap is UTF-8 bytes and the cut lands on a character boundary.
        let multi = String(repeating: "é", count: 40_000)
        DraftStore.save(
            DraftRecord(text: multi, base: 3, syncedText: multi,
                        conflictText: nil, conflictUpdatedAt: nil, dirty: false),
            for: ids.session, host: ids.host
        )
        let stored = DraftStore.record(for: ids.session, host: ids.host)?.text ?? ""
        XCTAssertEqual(stored.utf8.count, DraftStore.limit)
        XCTAssertEqual(stored, String(repeating: "é", count: DraftStore.limit / 2))
    }

    func testOldRecordJsonDecodesWithoutNewFields() throws {
        let old = #"{"text":"x","dirty":false}"#
        let decoded = try JSONDecoder().decode(DraftRecord.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.text, "x")
        XCTAssertNil(decoded.wroteWorkspaceRow)
        XCTAssertNil(decoded.pendingClear)
        XCTAssertNil(decoded.savedAt)

        let withAccounting = #"{"text":"x","base":5,"syncedText":"x","conflictText":null,"conflictUpdatedAt":null,"dirty":false,"savedAt":0}"#
        let accounted = try JSONDecoder().decode(DraftRecord.self, from: Data(withAccounting.utf8))
        XCTAssertEqual(accounted.base, 5)
        XCTAssertEqual(accounted.syncedText, "x")
        XCTAssertNil(accounted.wroteWorkspaceRow)
        XCTAssertNil(accounted.pendingClear)
    }

    func testPendingClearMarkerKeepsAnEmptyRecord() {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }

        DraftStore.save(
            DraftRecord(text: "", base: 100, syncedText: "old",
                        conflictText: nil, conflictUpdatedAt: nil, dirty: true,
                        wroteWorkspaceRow: true, pendingClear: true),
            for: ids.session, host: ids.host
        )
        let stored = DraftStore.record(for: ids.session, host: ids.host)
        XCTAssertEqual(stored?.text, "")
        XCTAssertEqual(stored?.pendingClear, true)
        XCTAssertEqual(stored?.wroteWorkspaceRow, true)

        // Without the marker an empty record is still "no draft".
        DraftStore.save(
            DraftRecord(text: "", base: nil, syncedText: "",
                        conflictText: nil, conflictUpdatedAt: nil, dirty: false),
            for: ids.session, host: ids.host
        )
        XCTAssertNil(DraftStore.record(for: ids.session, host: ids.host))
    }

    func testEmptySaveAndEnterDropTheLegacyKey() async {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }

        UserDefaults.standard.set("legacy", forKey: "dsh.draft." + ids.session)
        XCTAssertEqual(DraftStore.text(for: ids.session, host: ids.host), "legacy")

        DraftStore.save(
            DraftRecord(text: "fresh", base: 10, syncedText: "fresh",
                        conflictText: nil, conflictUpdatedAt: nil, dirty: false),
            for: ids.session, host: ids.host
        )
        XCTAssertEqual(DraftStore.text(for: ids.session, host: ids.host), "fresh")

        // With a v2 record present, entering still removes the old key.
        let caller = ScriptedDraftCaller()
        let sync = DraftSync(caller: caller, sessionId: ids.session, isBlank: false, cwd: nil, host: ids.host)
        _ = sync.enter()
        XCTAssertNil(DraftStore.legacyText(for: ids.session))
        await waitUntil("draft/get 发出") { caller.requestCount("draft/get") == 1 }
        let get = caller.requests("draft/get")[0]
        caller.respond(get.id, text: "fresh", updatedAt: 200)
        await waitUntil("进场读回落盘") {
            DraftStore.record(for: ids.session, host: ids.host)?.base == 200
        }

        // Play the user clearing the draft: the empty save must also drop the legacy key.
        UserDefaults.standard.set("legacy", forKey: "dsh.draft." + ids.session)
        DraftStore.save(
            DraftRecord(text: "", base: nil, syncedText: "",
                        conflictText: nil, conflictUpdatedAt: nil, dirty: false),
            for: ids.session, host: ids.host
        )
        XCTAssertNil(DraftStore.record(for: ids.session, host: ids.host))
        XCTAssertNil(DraftStore.legacyText(for: ids.session))
    }

    // MARK: - DraftSync around the core

    func testRefreshWhileWriteInFlightWaitsForWriteToFinish() async {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }
        let caller = ScriptedDraftCaller()
        let sync = DraftSync(caller: caller, sessionId: ids.session, isBlank: false, cwd: nil, host: ids.host)
        _ = sync.enter()
        await waitUntil("进场 get") { caller.requestCount("draft/get") == 1 }
        let entryGet = caller.requests("draft/get")[0]
        caller.respond(entryGet.id, text: "base", updatedAt: 100)
        await waitUntil("进场回填落盘") {
            DraftStore.record(for: ids.session, host: ids.host)?.text == "base"
        }

        sync.userEdited("typed")
        await waitUntil("去抖后发出 draft/set") { caller.requestCount("draft/set") == 1 }
        let set = caller.requests("draft/set")[0]
        XCTAssertEqual(set.args["text"]?.stringValue, "typed")
        XCTAssertEqual(set.args["baseUpdatedAt"]?.intValue, 100)

        sync.refresh()
        try? await Task.sleep(nanoseconds: 120_000_000)
        let getsWhileWriting = caller.requestCount("draft/get")
        XCTAssertEqual(getsWhileWriting, 1, "写在飞时 refresh 只登记，不发第二条 get")

        caller.respond(set.id, text: "typed", updatedAt: 200)
        await waitUntil("写收尾后补读") { caller.requestCount("draft/get") == 2 }
        let followUp = caller.requests("draft/get")[1]
        caller.respond(followUp.id, text: "typed", updatedAt: 200)
        try? await Task.sleep(nanoseconds: 120_000_000)
        await waitUntil("补读落盘") {
            DraftStore.record(for: ids.session, host: ids.host)?.base == 200
        }

        let setCount = caller.requestCount("draft/set")
        XCTAssertEqual(setCount, 1, "补读不应再发第二条写")
        let record = DraftStore.record(for: ids.session, host: ids.host)
        XCTAssertEqual(record?.syncedText, "typed")
        XCTAssertEqual(record?.dirty, false)
    }

    func testOutOfOrderGetsOnlyAcceptTheLatestRequest() async {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }
        let caller = ScriptedDraftCaller()
        let sync = DraftSync(caller: caller, sessionId: ids.session, isBlank: false, cwd: nil, host: ids.host)
        _ = sync.enter()
        await waitUntil("第一次 get") { caller.requestCount("draft/get") == 1 }
        let first = caller.requests("draft/get")[0]

        sync.refresh()
        await waitUntil("第二次 get") { caller.requestCount("draft/get") == 2 }
        let second = caller.requests("draft/get")[1]

        caller.respond(second.id, text: "new", updatedAt: 200)
        await waitUntil("新快照落盘") {
            DraftStore.record(for: ids.session, host: ids.host)?.text == "new"
        }

        caller.respond(first.id, text: "old", updatedAt: 100)
        try? await Task.sleep(nanoseconds: 120_000_000)
        let record = DraftStore.record(for: ids.session, host: ids.host)
        XCTAssertEqual(record?.text, "new")
        XCTAssertEqual(record?.base, 200)
        XCTAssertEqual(record?.syncedText, "new")
    }

    func testGetSuccessDoesNotClaimSyncedWhileAWriteIsQueued() async {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }
        let caller = ScriptedDraftCaller()
        let sync = DraftSync(caller: caller, sessionId: ids.session, isBlank: false, cwd: nil, host: ids.host)
        var lastSync: Bool?
        sync.onSyncState = { lastSync = $0 }
        _ = sync.enter()
        await waitUntil("进场 get") { caller.requestCount("draft/get") == 1 }
        let failedGet = caller.requests("draft/get")[0]
        caller.fail(failedGet.id)
        await waitUntil("读失败报未同步") { lastSync == true }

        sync.userEdited("typed")
        sync.refresh()
        await waitUntil("读重试 get") { caller.requestCount("draft/get") == 2 }
        let get = caller.requests("draft/get")[1]
        caller.respond(get.id, text: "", updatedAt: 0)
        await waitUntil("读结果入队写") { caller.requestCount("draft/set") == 1 }
        let set = caller.requests("draft/set")[0]
        XCTAssertEqual(set.args["text"]?.stringValue, "typed")
        XCTAssertEqual(lastSync, true, "写未落地时 get 成功不能误报已同步")

        caller.respond(set.id, text: "typed", updatedAt: 100)
        await waitUntil("写成功后收敛") { lastSync == false }
        let record = DraftStore.record(for: ids.session, host: ids.host)
        XCTAssertEqual(record?.syncedText, "typed")
        XCTAssertEqual(record?.base, 100)
    }

    func testRestoredPendingClearDeletesOldRemoteDraft() async {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }
        DraftStore.save(
            DraftRecord(text: "", base: 100, syncedText: "old",
                        conflictText: nil, conflictUpdatedAt: nil, dirty: true,
                        wroteWorkspaceRow: true, pendingClear: true),
            for: ids.session, host: ids.host
        )
        let caller = ScriptedDraftCaller()
        let sync = DraftSync(caller: caller, sessionId: ids.session, isBlank: true, cwd: "/x", host: ids.host)
        XCTAssertEqual(sync.enter(), "")
        await waitUntil("进场 get") { caller.requestCount("draft/get") == 1 }
        let get = caller.requests("draft/get")[0]
        XCTAssertEqual(get.args["cwd"]?.stringValue, "/x")
        caller.respond(get.id, text: "old", updatedAt: 100)
        await waitUntil("补写清空") { caller.requestCount("draft/set") == 1 }
        let clear = caller.requests("draft/set")[0]
        XCTAssertEqual(clear.args["text"]?.stringValue, "")
        XCTAssertEqual(clear.args["baseUpdatedAt"]?.intValue, 100)
        XCTAssertEqual(clear.args["cwd"]?.stringValue, "/x")

        caller.respond(clear.id, text: "", updatedAt: 200)
        await waitUntil("清空落地后移除缓存") {
            DraftStore.record(for: ids.session, host: ids.host) == nil
        }
    }

    func testClearWhileWriteIsRetryingPersistsPendingClearMarker() async {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }
        DraftStore.save(
            DraftRecord(text: "base", base: 0, syncedText: "base",
                        conflictText: nil, conflictUpdatedAt: nil, dirty: false),
            for: ids.session, host: ids.host
        )
        let caller = ScriptedDraftCaller()
        let sync = DraftSync(caller: caller, sessionId: ids.session, isBlank: false, cwd: nil, host: ids.host)
        var lastSync: Bool?
        sync.onSyncState = { lastSync = $0 }
        _ = sync.enter()
        await waitUntil("进场 get") { caller.requestCount("draft/get") == 1 }
        let entryGet = caller.requests("draft/get")[0]
        caller.respond(entryGet.id, text: "base", updatedAt: 0)
        await waitUntil("进场读回落盘") {
            DraftStore.record(for: ids.session, host: ids.host)?.syncedText == "base"
        }

        sync.userCleared()
        await waitUntil("清空写发出") { caller.requestCount("draft/set") == 1 }
        let clear = caller.requests("draft/set")[0]
        XCTAssertEqual(clear.args["text"]?.stringValue, "")
        var record = DraftStore.record(for: ids.session, host: ids.host)
        XCTAssertEqual(record?.text, "")
        XCTAssertEqual(record?.pendingClear, true, "清空写在飞时本地要留下待清空标记")

        caller.fail(clear.id)
        await waitUntil("清空写失败报未同步") { lastSync == true }
        record = DraftStore.record(for: ids.session, host: ids.host)
        XCTAssertEqual(record?.pendingClear, true, "重试等待期标记不能丢")
    }

    func testNewWriteCancelsPendingRetryTimer() async {
        let ids = identifiers()
        defer {
            DraftStore.remove(for: ids.session, host: ids.host)
            DraftStore.forgetLegacy(for: ids.session)
        }
        let caller = ScriptedDraftCaller()
        DraftStore.save(
            DraftRecord(text: "base", base: nil, syncedText: nil,
                        conflictText: nil, conflictUpdatedAt: nil, dirty: false),
            for: ids.session, host: ids.host
        )
        let sync = DraftSync(caller: caller, sessionId: ids.session, isBlank: false, cwd: nil, host: ids.host)
        var lastSync: Bool?
        sync.onSyncState = { lastSync = $0 }
        _ = sync.enter()
        await waitUntil("进场 get") { caller.requestCount("draft/get") == 1 }
        let entryGet = caller.requests("draft/get")[0]
        caller.respond(entryGet.id, text: "base", updatedAt: 0)
        await waitUntil("进场读回落盘") {
            DraftStore.record(for: ids.session, host: ids.host)?.base == 0
        }

        sync.userEdited("first")
        await waitUntil("第一次写") { caller.requestCount("draft/set") == 1 }
        let first = caller.requests("draft/set")[0]
        caller.fail(first.id)
        await waitUntil("写失败进入重试等待") { lastSync == true }

        sync.userEdited("second")
        await waitUntil("新写发出") { caller.requestCount("draft/set") == 2 }
        let second = caller.requests("draft/set")[1]
        XCTAssertEqual(second.args["text"]?.stringValue, "second")
        // Keep the new write in flight across the old 3 s retry deadline.
        try? await Task.sleep(nanoseconds: 3_200_000_000)
        let setCount = caller.requestCount("draft/set")
        XCTAssertEqual(setCount, 2, "旧重试定时器必须在新写开始时取消")

        caller.respond(second.id, text: "second", updatedAt: 100)
        await waitUntil("新写成功") {
            DraftStore.record(for: ids.session, host: ids.host)?.syncedText == "second"
        }
    }
}

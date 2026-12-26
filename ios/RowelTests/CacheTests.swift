/// 列表/工作区/快照缓存按主机分键。
import XCTest
@testable import Rowel

final class CacheTests: XCTestCase {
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

    func testBoardCacheSeparatesHosts() {
        let a = JSONValue.object(["items": .array([.object(["sessionId": .string("s-a")])])])
        let b = JSONValue.object(["items": .array([.object(["sessionId": .string("s-b")])])])
        let wa = JSONValue.object(["items": .array([.object(["workspaceId": .string("w-a")])])])
        let wb = JSONValue.object(["items": .array([.object(["workspaceId": .string("w-b")])])])

        BoardCache.saveSessions(a, host: "host-a:22")
        BoardCache.saveSessions(b, host: "host-b:22")
        BoardCache.saveWorkspaces(wa, host: "host-a:22")
        BoardCache.saveWorkspaces(wb, host: "host-b:22")
        BoardCache.flush()

        func first(_ value: JSONValue?, _ key: String) -> String? {
            value?["items"]?.arrayValue?.first?[key]?.stringValue
        }
        XCTAssertEqual(first(BoardCache.loadSessions(host: "host-a:22"), "sessionId"), "s-a")
        XCTAssertEqual(first(BoardCache.loadSessions(host: "host-b:22"), "sessionId"), "s-b")
        XCTAssertNil(BoardCache.loadSessions(host: "host-c:22"))
        XCTAssertEqual(first(BoardCache.loadWorkspaces(host: "host-a:22"), "workspaceId"), "w-a")
        XCTAssertEqual(first(BoardCache.loadWorkspaces(host: "host-b:22"), "workspaceId"), "w-b")
        XCTAssertNil(BoardCache.loadWorkspaces(host: "host-c:22"))

        BoardCache.clear()
        XCTAssertNil(BoardCache.loadSessions(host: "host-a:22"))
        XCTAssertNil(BoardCache.loadSessions(host: "host-b:22"))
    }

    func testSnapshotCacheSeparatesHosts() async {
        let a = JSONValue.object(["cursor": .number(3), "records": .array([])])
        let b = JSONValue.object(["cursor": .number(9), "records": .array([])])

        let savedA = await SnapshotCache.save(a, sessionId: "same-session", host: "host-a:22")
        let savedB = await SnapshotCache.save(b, sessionId: "same-session", host: "host-b:22")
        guard case .saved(_, let itemsA) = savedA else { return XCTFail("save A failed: \(savedA)") }
        guard case .saved(_, let itemsB) = savedB else { return XCTFail("save B failed: \(savedB)") }
        XCTAssertEqual(itemsA, 0)
        XCTAssertEqual(itemsB, 0)

        XCTAssertEqual(SnapshotCache.load(sessionId: "same-session", host: "host-a:22"), a)
        XCTAssertEqual(SnapshotCache.load(sessionId: "same-session", host: "host-b:22"), b)
        XCTAssertNil(SnapshotCache.load(sessionId: "same-session", host: "host-c:22"))
        XCTAssertNil(SnapshotCache.load(sessionId: "other-session", host: "host-a:22"))
        let sizeA = SnapshotCache.byteSize(sessionId: "same-session", host: "host-a:22")
        let sizeB = SnapshotCache.byteSize(sessionId: "same-session", host: "host-b:22")
        XCTAssertNotNil(sizeA)
        XCTAssertGreaterThan(sizeA ?? 0, 0)
        XCTAssertNotNil(sizeB)
        XCTAssertNil(SnapshotCache.byteSize(sessionId: "same-session", host: "host-c:22"))
        XCTAssertGreaterThan(SnapshotCache.sizeInBytes, 0)

        SnapshotCache.clear()
        XCTAssertNil(SnapshotCache.load(sessionId: "same-session", host: "host-a:22"))
        XCTAssertNil(SnapshotCache.load(sessionId: "same-session", host: "host-b:22"))
    }
}

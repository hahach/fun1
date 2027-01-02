import Foundation
import XCTest
@testable import Rowel

/// 进程内会话窗口：取走即删、最近使用、会话数与总条数上限、主机与会话隔离。
@MainActor
final class ConversationWindowStoreTests: XCTestCase {
    private func conversation(_ sessionId: String, items: Int = 1) -> Conversation {
        let held = Conversation(sessionId: sessionId)
        guard items > 0 else { return held }
        let events: [JSONValue] = (0..<items).map { index in
            .object([
                "type": .string("user/message"),
                "seq": .number(Double(index)),
                "time": .number(1_700_000_000_000),
                "data": .object([
                    "id": .string("m\(index)"),
                    "content": .array([.object(["type": .string("text"), "text": .string("消息 \(index)")])]),
                    "source": .object(["kind": .string("user")]),
                ]),
            ])
        }
        held.adopt(snapshot: snapshot(events))
        return held
    }

    func testTakeRemovesTheWindow() {
        let store = ConversationWindowStore()
        let first = conversation("s1")

        store.put(host: "h1", sessionId: "s1", conversation: first)

        XCTAssertTrue(store.take(host: "h1", sessionId: "s1") === first)
        XCTAssertNil(store.take(host: "h1", sessionId: "s1"))
        XCTAssertEqual(store.count, 0)
    }

    func testEmptyWindowIsNotKept() {
        let store = ConversationWindowStore()
        store.put(host: "h1", sessionId: "s1", conversation: conversation("s1", items: 0))
        XCTAssertNil(store.take(host: "h1", sessionId: "s1"))
        XCTAssertEqual(store.count, 0)
    }

    func testConversationLargerThanTheCapIsNotKept() {
        let store = ConversationWindowStore(limit: 3, maxItems: 4)
        store.put(host: "h", sessionId: "big", conversation: conversation("big", items: 5))
        XCTAssertNil(store.take(host: "h", sessionId: "big"))
    }

    /// 存过一次（同键）之后换成一个超上限的窗口：旧的不留。
    func testAnOversizedReplacementDropsTheEarlierWindow() {
        let store = ConversationWindowStore(limit: 3, maxItems: 4)
        store.put(host: "h", sessionId: "s1", conversation: conversation("s1", items: 1))
        store.put(host: "h", sessionId: "s1", conversation: conversation("s1", items: 5))
        XCTAssertNil(store.take(host: "h", sessionId: "s1"))
    }

    func testLeastRecentlyUsedIsEvictedAtTheSessionLimit() {
        let store = ConversationWindowStore(limit: 3, maxItems: 100)
        let a = conversation("a")
        let b = conversation("b")
        let c = conversation("c")
        let d = conversation("d")
        store.put(host: "h", sessionId: "a", conversation: a)
        store.put(host: "h", sessionId: "b", conversation: b)
        store.put(host: "h", sessionId: "c", conversation: c)
        // 再放一次 a：a 变成最近使用，最旧的是 b。
        store.put(host: "h", sessionId: "a", conversation: a)
        store.put(host: "h", sessionId: "d", conversation: d)

        XCTAssertNil(store.take(host: "h", sessionId: "b"), "最久未用的被淘汰")
        XCTAssertTrue(store.take(host: "h", sessionId: "a") === a)
        XCTAssertTrue(store.take(host: "h", sessionId: "c") === c)
        XCTAssertTrue(store.take(host: "h", sessionId: "d") === d)
    }

    func testOldestWindowIsEvictedWhenTheTotalItemCapIsExceeded() {
        let store = ConversationWindowStore(limit: 3, maxItems: 5)
        let older = conversation("older", items: 4)
        let newer = conversation("newer", items: 2)
        store.put(host: "h", sessionId: "older", conversation: older)
        store.put(host: "h", sessionId: "newer", conversation: newer)

        XCTAssertNil(store.take(host: "h", sessionId: "older"), "总量超了先淘汰最久未用")
        XCTAssertTrue(store.take(host: "h", sessionId: "newer") === newer)
    }

    func testHostAndSessionArePartOfTheKey() {
        let store = ConversationWindowStore()
        let one = conversation("s1")
        let sameSessionOtherHost = conversation("s1")
        let otherSession = conversation("s2")
        store.put(host: "h1", sessionId: "s1", conversation: one)
        store.put(host: "h2", sessionId: "s1", conversation: sameSessionOtherHost)
        store.put(host: "h1", sessionId: "s2", conversation: otherSession)

        XCTAssertTrue(store.take(host: "h1", sessionId: "s1") === one)
        XCTAssertTrue(store.take(host: "h2", sessionId: "s1") === sameSessionOtherHost)
        XCTAssertTrue(store.take(host: "h1", sessionId: "s2") === otherSession)
    }

    func testRemoveForgetsOneSessionOneHostOrEverything() {
        let store = ConversationWindowStore()
        let a = conversation("a")
        let b = conversation("b")
        let c = conversation("c")
        store.put(host: "h1", sessionId: "a", conversation: a)
        store.put(host: "h1", sessionId: "b", conversation: b)
        store.put(host: "h2", sessionId: "c", conversation: c)

        store.remove(host: "h1", sessionId: "a")
        XCTAssertNil(store.take(host: "h1", sessionId: "a"))
        XCTAssertTrue(store.take(host: "h1", sessionId: "b") === b)

        store.put(host: "h1", sessionId: "b", conversation: b)
        store.remove(host: "h1")
        XCTAssertNil(store.take(host: "h1", sessionId: "b"))
        XCTAssertTrue(store.take(host: "h2", sessionId: "c") === c)

        store.put(host: "h2", sessionId: "c", conversation: c)
        store.removeAll()
        XCTAssertEqual(store.count, 0)
        XCTAssertNil(store.take(host: "h2", sessionId: "c"))
    }
}

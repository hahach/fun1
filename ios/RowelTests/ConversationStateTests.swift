import XCTest
@testable import Rowel

/// 忙态与 DSH `session/state` 的核对规则。
/// 长轮次的 `turn/start` 会被尾部快照截掉，`session/state` 是补上忙态的第三个来源；
/// 这里锁住它的取舍：true 立即置忙，false 只清不再有本地发送在途的乐观忙态。
@MainActor
final class ConversationStateTests: XCTestCase {
    private func conversation() -> Conversation {
        Conversation(sessionId: "s1")
    }

    func testLiveRunningTrueMakesTheConversationBusyAtOnce() {
        let held = conversation()
        XCTAssertFalse(held.running)

        let kept = held.reconcileLiveRunning(true, localBusy: false, sendInFlight: false)

        XCTAssertFalse(kept)
        XCTAssertTrue(held.running, "state true must make the page busy even when the snapshot missed turn/start")
    }

    func testLiveRunningFalseClearsAStaleFold() {
        let held = conversation()
        held.setRunning(true)
        XCTAssertTrue(held.running)

        let kept = held.reconcileLiveRunning(false, localBusy: false, sendInFlight: false)

        XCTAssertFalse(kept)
        XCTAssertFalse(held.running, "the server says the turn ended")
    }

    func testLiveRunningFalseKeepsLocalBusyWhileSendIsInFlight() {
        let held = conversation()
        held.setRunning(true)

        let kept = held.reconcileLiveRunning(false, localBusy: true, sendInFlight: true)

        XCTAssertTrue(kept, "the server may not have started the local send yet")
        XCTAssertFalse(held.running, "the stale fold still clears; only the optimistic send is protected")
    }

    func testLiveRunningFalseClearsLocalBusyAfterSendSettles() {
        let held = conversation()

        let kept = held.reconcileLiveRunning(false, localBusy: true, sendInFlight: false)

        XCTAssertFalse(kept, "no RPC is in flight, so a false answer retires the optimistic busy state")
        XCTAssertFalse(held.running)
    }

    func testLiveRunningTrueKeepsLocalBusy() {
        let held = conversation()

        let kept = held.reconcileLiveRunning(true, localBusy: true, sendInFlight: false)

        XCTAssertTrue(kept)
        XCTAssertTrue(held.running)
    }
}

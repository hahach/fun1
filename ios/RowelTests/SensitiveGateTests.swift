/// SensitiveGate 回前台验证，以及与 AppLock 的交叉场景。
///
/// 认证器与时钟都可注入；系统认证面板往返用 AuthActivity 的计数模拟。

import XCTest
@testable import Rowel

private final class GateStubAuthenticator: Authenticator, @unchecked Sendable {
    var available = true
    var answer: AuthFailure?
    private(set) var attempts = 0

    func isAvailable() -> Bool { available }

    func authenticate(reason: String) async -> AuthFailure? {
        attempts += 1
        return answer
    }
}

private final class GateClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_700_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    func read() -> Date { now }
}

@MainActor
final class SensitiveGateTests: XCTestCase {
    private var suiteName: String!
    private var suite: UserDefaults!
    private var stub: GateStubAuthenticator!
    private var clock: GateClock!

    override func setUp() {
        super.setUp()
        suiteName = "rowel.gate.tests.\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)
        stub = GateStubAuthenticator()
        clock = GateClock()
    }

    override func tearDown() {
        suite.removePersistentDomain(forName: suiteName)
        suite = nil
        stub = nil
        clock = nil
        super.tearDown()
    }

    private func makeGate(idleSeconds: Double = 60) -> SensitiveGate {
        suite.set(idleSeconds, forKey: "security.idleSeconds")
        return SensitiveGate(authenticator: stub, defaults: suite, now: clock.read)
    }

    private func makeLock(delay: LockDelay, idleSeconds: Double = 60) -> AppLock {
        suite.set(true, forKey: "rowel.lock.enabled.v1")
        suite.set(delay.rawValue, forKey: "rowel.lock.delay.v1")
        suite.set(idleSeconds, forKey: "security.idleSeconds")
        return AppLock(authenticator: stub, defaults: suite, enabledByDefault: true, now: clock.read)
    }

    // MARK: - idleSeconds = 0「每次」

    func testIdleZeroAsksOnAnyRecordedDeparture() async {
        let gate = makeGate(idleSeconds: 0)
        gate.sessionStarted()
        gate.resignedActive()
        clock.advance(0.5)
        await gate.becameActive(lockLocked: false)
        XCTAssertEqual(stub.attempts, 1, "「每次」不能再被 2 秒下限吞掉")
    }

    func testIdleZeroExcludesAuthenticationPanelDeparture() async {
        let gate = makeGate(idleSeconds: 0)
        gate.sessionStarted()
        AuthActivity.begin()
        defer { AuthActivity.end() }
        gate.resignedActive()
        clock.advance(0.5)
        await gate.becameActive(lockLocked: false)
        XCTAssertEqual(stub.attempts, 0, "系统认证面板往返不算离开")
    }

    func testIdleZeroPanelReturnSkipsAndDropsDeparture() async {
        let gate = makeGate(idleSeconds: 0)
        gate.sessionStarted()
        gate.resignedActive()
        clock.advance(0.5)

        AuthActivity.begin()
        await gate.becameActive(lockLocked: false)
        AuthActivity.end()
        XCTAssertEqual(stub.attempts, 0, "面板关闭的回前台不验证")

        // 面板往返已清掉离开时刻：下一次回前台不再拿旧计时补验。
        await gate.becameActive(lockLocked: false)
        XCTAssertEqual(stub.attempts, 0)
    }

    func testPositiveIdleKeepsTwoSecondFloor() async {
        let gate = makeGate(idleSeconds: 60)
        gate.sessionStarted()
        gate.resignedActive()
        clock.advance(1)
        await gate.becameActive(lockLocked: false)
        XCTAssertEqual(stub.attempts, 0)
    }

    func testPositiveIdleAsksAtThreshold() async {
        let gate = makeGate(idleSeconds: 60)
        gate.sessionStarted()
        gate.resignedActive()
        clock.advance(60)
        await gate.becameActive(lockLocked: false)
        XCTAssertEqual(stub.attempts, 1)
    }

    func testUpdatedIdleSecondsTakesEffectWithoutRebuildingGate() async {
        let gate = makeGate(idleSeconds: 60)
        gate.sessionStarted()
        gate.resignedActive()
        clock.advance(5)
        suite.set(0.0, forKey: "security.idleSeconds")
        await gate.becameActive(lockLocked: false)
        XCTAssertEqual(stub.attempts, 1, "设置页把阈值改成「每次」后立即生效")
    }

    func testRefusalReasksOnNextReturnEvenWithinIdle() async {
        let gate = makeGate(idleSeconds: 60)
        stub.answer = .refused
        gate.sessionStarted()
        gate.resignedActive()
        clock.advance(60)
        await gate.becameActive(lockLocked: false)
        XCTAssertEqual(stub.attempts, 1)

        stub.answer = nil
        gate.resignedActive()
        clock.advance(1)
        await gate.becameActive(lockLocked: false)
        XCTAssertEqual(stub.attempts, 2, "上次被拒后下次回前台无视阈值必须再验")
    }

    // MARK: - 锁开着但还没到延时

    func testEnabledLockBeforeItsDelayStillLetsGateVerify() async {
        let lock = makeLock(delay: .oneHour, idleSeconds: 60)
        await lock.unlock()
        XCTAssertFalse(lock.isLocked, "前提：已解锁")

        let gate = makeGate(idleSeconds: 60)
        gate.sessionStarted()

        lock.willResignActive()
        gate.resignedActive()
        clock.advance(120)
        lock.didBecomeActive()
        XCTAssertFalse(lock.isLocked, "1 小时延时未到，锁没有接管")

        let before = stub.attempts
        await gate.becameActive(lockLocked: lock.isLocked)
        XCTAssertEqual(stub.attempts, before + 1, "锁开着但未上锁时闸门必须验证")
    }

    func testLockedLockTakesOverTheReturnCheck() async {
        let lock = makeLock(delay: .oneMinute, idleSeconds: 60)
        await lock.unlock()
        XCTAssertFalse(lock.isLocked)

        let gate = makeGate(idleSeconds: 60)
        gate.sessionStarted()

        lock.willResignActive()
        gate.resignedActive()
        clock.advance(61)
        lock.didBecomeActive()
        XCTAssertTrue(lock.isLocked, "延时已到，锁屏接管")

        let before = stub.attempts
        await gate.becameActive(lockLocked: lock.isLocked)
        XCTAssertEqual(stub.attempts, before, "锁屏真正上锁时闸门不弹第二次")
    }
}

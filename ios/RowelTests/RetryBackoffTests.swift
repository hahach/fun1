import XCTest
@testable import Rowel

final class RetryBackoffTests: XCTestCase {
    private let policy = RetryBackoff(
        initialDelay: 1,
        multiplier: 2,
        maximumDelay: 30,
        jitterFraction: 0.2
    )

    func testSequenceWithoutJitter() {
        let expected: [TimeInterval] = [1, 2, 4, 8, 16, 30]
        for (index, delay) in expected.enumerated() {
            let attempt = index + 1
            XCTAssertEqual(
                policy.delay(forAttempt: attempt, jitterUnit: 0.5),
                delay,
                accuracy: 0.0001,
                "第 \(attempt) 次失败"
            )
        }
    }

    func testJitterBoundsAndCap() {
        // 第 1 次：1s ±20%，不许越界。
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: 0), 0.8, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: 1), 1.2, accuracy: 0.0001)
        // 上限是硬顶：原始 32s 抖动后仍不超过 30s。
        for unit in stride(from: 0.0, through: 1.0, by: 0.1) {
            XCTAssertLessThanOrEqual(
                policy.delay(forAttempt: 6, jitterUnit: unit),
                30,
                "jitterUnit=\(unit)"
            )
        }
        XCTAssertEqual(policy.delay(forAttempt: 99, jitterUnit: 0.5), 30, accuracy: 0.0001)
    }

    func testSuccessResetsSequence() {
        var state = RetryBackoffState()
        XCTAssertEqual(state.recordFailure(using: policy, jitterUnit: 0.5), 1, accuracy: 0.0001)
        XCTAssertEqual(state.recordFailure(using: policy, jitterUnit: 0.5), 2, accuracy: 0.0001)
        XCTAssertEqual(state.attempt, 2)

        state.reset()
        XCTAssertEqual(state.attempt, 0)
        XCTAssertEqual(state.recordFailure(using: policy, jitterUnit: 0.5), 1, accuracy: 0.0001)
    }

    func testSessionScaleUsesCursorFirst() {
        // cursor 是服务端折过的日志事件数，3000 是大会话分界。
        XCTAssertFalse(SessionScale.isLarge(eventCursor: 2_999, itemCount: 10, cacheBytes: 10))
        XCTAssertTrue(SessionScale.isLarge(eventCursor: 3_000, itemCount: 10, cacheBytes: 10))
        XCTAssertTrue(SessionScale.isLarge(eventCursor: 11_000, itemCount: 0, cacheBytes: nil))
    }

    func testSessionScaleFallsBackToItemsAndBytes() {
        XCTAssertFalse(SessionScale.isLarge(eventCursor: nil, itemCount: 2_999, cacheBytes: nil))
        XCTAssertTrue(SessionScale.isLarge(eventCursor: nil, itemCount: 3_000, cacheBytes: nil))
        XCTAssertTrue(SessionScale.isLarge(eventCursor: nil, itemCount: 1, cacheBytes: 1_024 * 1_024))
        XCTAssertFalse(SessionScale.isLarge(eventCursor: nil, itemCount: 1, cacheBytes: 1_024 * 1_024 - 1))
    }
}

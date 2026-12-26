import Foundation
import XCTest
@testable import DshClientCore

final class TunnelProbeTests: XCTestCase {
    /// 已取消的任务不再发请求，返回专门的 cancelled 结果而不是 unreachable/noResponse。
    func testCancelledTaskReturnsCancelledOutcome() async {
        let gate = AsyncStream<Void>.makeStream()
        let task = Task { () -> TunnelProbe in
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            return await TunnelProbe.check(localPort: 9, timeout: 1)
        }
        task.cancel()
        gate.continuation.yield()
        let probe = await task.value

        XCTAssertEqual(probe.outcome, .cancelled)
        XCTAssertFalse(probe.isAlive)
        XCTAssertFalse(probe.timedOut)
        XCTAssertTrue(probe.summary.hasPrefix("已取消"))
    }
}

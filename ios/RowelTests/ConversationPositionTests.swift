import Foundation
import XCTest
@testable import Rowel

final class ConversationPositionTests: XCTestCase {
    private func position(_ offsetY: Double?) -> ConversationPosition {
        ConversationPosition(
            topId: "", rowId: nil, offsetY: offsetY, atBottom: false,
            savedAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// 贴顶记录的偏移是 -adjustedContentInset.top，负值也能作为恢复落点。
    func testTopInsetOffsetIsValid() {
        XCTAssertTrue(position(-116).hasValidOffset)
        XCTAssertTrue(position(0).hasValidOffset)
        XCTAssertTrue(position(130.5).hasValidOffset)
    }

    func testMissingOrNonFiniteOffsetIsInvalid() {
        XCTAssertFalse(position(nil).hasValidOffset)
        XCTAssertFalse(position(.nan).hasValidOffset)
        XCTAssertFalse(position(.infinity).hasValidOffset)
    }
}

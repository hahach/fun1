import UIKit
import XCTest
@testable import Rowel

final class TranscriptScrollerRestoreTests: XCTestCase {
    /// 滚动内容高与 SwiftUI 布局高实测稳定相差 26～27px；旧缓存高度与新一代差得远时不能算量稳。
    func testContentSizeSettledRejectsStaleCacheHeight() {
        XCTAssertTrue(TranscriptScroller.contentSizeSettled(contentHeight: 3473, layoutHeight: 3446))
        XCTAssertTrue(TranscriptScroller.contentSizeSettled(contentHeight: 1663, layoutHeight: 1636))
        XCTAssertFalse(TranscriptScroller.contentSizeSettled(contentHeight: 3473, layoutHeight: 1636))
    }
}

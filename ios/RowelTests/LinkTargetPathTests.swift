import XCTest
@testable import Rowel

/// 会话页点链接与长按复制共用 `LinkTargetPath`：片段只给复制路径，预览路径必须去掉；
/// `~/` 展开到家目录；其余相对路径按会话 cwd 补全成本机绝对路径。
final class LinkTargetPathTests: XCTestCase {
    func testPreviewPathDropsFragmentForCopyKeepsIt() {
        let url = URL(string: "file:///Users/me/docs/a.md#L12-L30")!
        XCTAssertEqual(LinkTargetPath.absolute(from: url, cwd: nil), "/Users/me/docs/a.md#L12-L30")
        XCTAssertEqual(LinkTargetPath.absolute(from: url, cwd: nil, keepingFragment: false), "/Users/me/docs/a.md")
    }

    func testRelativeLinkUsesCwdAndDropsFragmentForPreview() {
        let url = URL(string: "docs/a.md#L1")!
        XCTAssertEqual(LinkTargetPath.absolute(from: url, cwd: "/work"), "/work/docs/a.md#L1")
        XCTAssertEqual(LinkTargetPath.absolute(from: url, cwd: "/work", keepingFragment: false), "/work/docs/a.md")
    }

    func testTildeExpands() {
        let url = URL(string: "~/notes/a.md")!
        let expected = ((NSHomeDirectory() as NSString).appendingPathComponent("notes/a.md") as NSString).standardizingPath
        XCTAssertEqual(LinkTargetPath.absolute(from: url, cwd: "/work"), expected)
    }

    func testExternalLinkIsNotALocalPath() {
        XCTAssertNil(LinkTargetPath.absolute(from: URL(string: "https://example.com/a")!, cwd: "/work"))
    }
}

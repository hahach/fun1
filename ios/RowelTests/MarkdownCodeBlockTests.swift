/// A code block drawn in slices must draw every character, once.
///
/// The slices exist only to keep expensive code rendering bounded per slice;
/// this is the boundary the screen depends on.

import XCTest
@testable import Rowel

final class MarkdownCodeBlockTests: XCTestCase {
    /// A code block drawn in slices must draw every character, once.
    func testCodeSlicesAreLossless() {
        for lines in [0, 1, 39, 40, 41, 80, 81, 1_000] {
            let text = (0..<lines).map { "line \($0)" }.joined(separator: "\n")
            let slices = CodeBlock.slices(text)
            XCTAssertEqual(slices.joined(separator: "\n"), text, "\(lines) lines")
            XCTAssertTrue(slices.dropLast().allSatisfy { $0.components(separatedBy: "\n").count == CodeBlock.sliceLines })
        }
        XCTAssertEqual(CodeBlock.slices("ends with a newline\n").joined(separator: "\n"), "ends with a newline\n")
    }
}

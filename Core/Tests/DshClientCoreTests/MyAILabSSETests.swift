import Foundation
import XCTest
@testable import DshClientCore

final class MyAILabSSETests: XCTestCase {
    func testSingleFrame() {
        let frames = SSEParser.parse("event: delta\ndata: hello\n\n")
        XCTAssertEqual(frames, [SSEFrame(event: "delta", data: "hello")])
    }

    func testDefaultEventIsNil() {
        let frames = SSEParser.parse("data: hi\n\n")
        XCTAssertEqual(frames, [SSEFrame(event: nil, data: "hi")])
    }

    func testMultipleFrames() {
        let text = "event: status\ndata: started\n\nevent: delta\ndata: one\n\nevent: delta\ndata: two\n\n"
        XCTAssertEqual(SSEParser.parse(text), [
            SSEFrame(event: "status", data: "started"),
            SSEFrame(event: "delta", data: "one"),
            SSEFrame(event: "delta", data: "two"),
        ])
    }

    func testMultiLineDataJoinedWithNewline() {
        let frames = SSEParser.parse("event: message\ndata: line1\ndata: line2\ndata: line3\n\n")
        XCTAssertEqual(frames, [SSEFrame(event: "message", data: "line1\nline2\nline3")])
    }

    func testCRLFLineEndings() {
        let frames = SSEParser.parse("event: delta\r\ndata: hello\r\n\r\n")
        XCTAssertEqual(frames, [SSEFrame(event: "delta", data: "hello")])
    }

    func testCommentsAndUnknownFieldsIgnored() {
        let text = ": keep-alive\nid: 42\nretry: 1000\nevent: delta\n: inline comment\ndata: payload\n\n"
        XCTAssertEqual(SSEParser.parse(text), [SSEFrame(event: "delta", data: "payload")])
    }

    func testBlankLinesWithoutDataDoNotEmitFrames() {
        let text = "\n\n\n\nevent: stale\n\ndata: ok\n\n"
        XCTAssertEqual(SSEParser.parse(text), [SSEFrame(event: nil, data: "ok")])
    }

    func testEventFieldResetsAfterBlankLine() {
        let text = "event: stale\n\ndata: x\n\n"
        XCTAssertEqual(SSEParser.parse(text), [SSEFrame(event: nil, data: "x")])
    }

    func testFieldWithoutColonIsTreatedAsEmptyValue() {
        // 无冒号的 `data` 行按 SSE 规范是空值 data 行。
        let frames = SSEParser.parse("data\ndata\n\n")
        XCTAssertEqual(frames, [SSEFrame(event: nil, data: "\n")])
    }

    func testLeadingSpaceAfterColonStrippedOnce() {
        let frames = SSEParser.parse("data:  two spaces\n\n")
        XCTAssertEqual(frames, [SSEFrame(event: nil, data: " two spaces")])
    }

    func testFinishFlushesTrailingFrameWithoutBlankLine() {
        let frames = SSEParser.parse("event: delta\ndata: tail")
        XCTAssertEqual(frames, [SSEFrame(event: "delta", data: "tail")])
    }

    func testIncrementalByteByByte() {
        let text = "event: delta\ndata: 你好\n\nevent: done\ndata: {}"
        var parser = SSEParser()
        var frames: [SSEFrame] = []
        for byte in Data(text.utf8) {
            frames.append(contentsOf: parser.feed(byte))
        }
        // 第二帧未以空行结束，feed 期间只出第一帧。
        XCTAssertEqual(frames, [SSEFrame(event: "delta", data: "你好")])
        frames.append(contentsOf: parser.finish())
        XCTAssertEqual(frames, [
            SSEFrame(event: "delta", data: "你好"),
            SSEFrame(event: "done", data: "{}"),
        ])
    }

    func testIncrementalChunkedDataSplitsCRLFAndUTF8() {
        let text = "data: 第一\r\n\r\ndata: 第二\r\n\r\n"
        let bytes = Array(text.utf8)
        var parser = SSEParser()
        var frames: [SSEFrame] = []
        // 按 3 字节切块，故意切开多字节 UTF-8 字符与 CRLF。
        var index = 0
        while index < bytes.count {
            let end = min(index + 3, bytes.count)
            frames.append(contentsOf: parser.feed(Data(bytes[index..<end])))
            index = end
        }
        frames.append(contentsOf: parser.finish())
        XCTAssertEqual(frames, [
            SSEFrame(event: nil, data: "第一"),
            SSEFrame(event: nil, data: "第二"),
        ])
    }

    func testFinishIsIdempotentAndResetsState() {
        var parser = SSEParser()
        var frames = parser.feed(Data("event: a\ndata: b\n".utf8))
        XCTAssertEqual(frames, [])
        frames = parser.finish()
        XCTAssertEqual(frames, [SSEFrame(event: "a", data: "b")])
        XCTAssertEqual(parser.finish(), [])
        XCTAssertEqual(parser.feed(Data("data: c\n\n".utf8)), [SSEFrame(event: nil, data: "c")])
    }

    func testEmptyInput() {
        XCTAssertEqual(SSEParser.parse(""), [])
    }
}

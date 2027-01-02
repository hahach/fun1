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

    /// 老记录没有 rowOffsetY：照样解出，只当“不知道行内偏移”，不整条记录作废。
    func testOldRecordWithoutRowOffsetStillDecodes() throws {
        let data = Data("""
        {"topId":"","rowId":"process-a2","offsetY":374,"atBottom":false,"savedAt":0}
        """.utf8)
        let record = try JSONDecoder().decode(ConversationPosition.self, from: data)
        XCTAssertEqual(record.rowId, "process-a2")
        XCTAssertNil(record.rowOffsetY)
        XCTAssertTrue(record.hasValidOffset)
    }

    func testRowOffsetRoundTrips() throws {
        let record = ConversationPosition(
            topId: "", rowId: "u1", rowOffsetY: 120.5, offsetY: 374,
            atBottom: false, savedAt: Date(timeIntervalSince1970: 0)
        )
        let decoded = try JSONDecoder().decode(ConversationPosition.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.rowOffsetY, 120.5)
        XCTAssertEqual(decoded, record)
    }

    /// 行锚只在顶行与探针同一行、同一布局代次时才记；量不到就只留像素偏移。
    func testRowAnchorNeedsTheProbeOfTheSameRowAndGeneration() {
        XCTAssertEqual(ConversationPosition.measuredRow(
            topId: "u1", probeId: "u1", probeGeneration: 3, generation: 3
        ), "u1")
        XCTAssertNil(ConversationPosition.measuredRow(topId: "u1", probeId: "u2", probeGeneration: 3, generation: 3))
        XCTAssertNil(ConversationPosition.measuredRow(topId: "u1", probeId: "u1", probeGeneration: 2, generation: 3))
        XCTAssertNil(ConversationPosition.measuredRow(topId: "u1", probeId: nil, probeGeneration: 3, generation: 3))
        XCTAssertNil(ConversationPosition.measuredRow(topId: nil, probeId: nil, probeGeneration: 3, generation: 3))
        XCTAssertNil(ConversationPosition.measuredRow(topId: "", probeId: "", probeGeneration: 3, generation: 3))
    }

    /// 归档清位置只删那一台主机上的那一条会话，别的主机/会话不动。
    func testRemovingAPositionForgetsOnlyThatHostAndSession() {
        let host = "position-test-\(UUID().uuidString):22"
        let sessionId = "s-\(UUID().uuidString)"
        let otherSession = "s-\(UUID().uuidString)"
        ConversationPositionStore.save(position(130), sessionId: sessionId, host: host)
        ConversationPositionStore.save(position(240), sessionId: otherSession, host: host)
        ConversationPositionStore.save(position(350), sessionId: sessionId, host: host + "-b")
        XCTAssertNotNil(ConversationPositionStore.load(sessionId: sessionId, host: host))

        ConversationPositionStore.remove(sessionId: sessionId, host: host)

        XCTAssertNil(ConversationPositionStore.load(sessionId: sessionId, host: host))
        XCTAssertNotNil(ConversationPositionStore.load(sessionId: otherSession, host: host), "别的会话不受影响")
        XCTAssertNotNil(ConversationPositionStore.load(sessionId: sessionId, host: host + "-b"), "别的主机不受影响")
        ConversationPositionStore.remove(sessionId: otherSession, host: host)
        ConversationPositionStore.remove(sessionId: sessionId, host: host + "-b")
    }
}

/// 进场按行 id 找回记录位置：过程段 id 由段内首件派生，前插一页后会换主。
final class TranscriptAnchorTests: XCTestCase {
    private func thought(_ id: String) -> ConversationItem {
        .assistant(AssistantTurn(
            id: id, turn: 0, step: 0, text: "", reasoning: "thinking",
            complete: true, at: Date(timeIntervalSince1970: 0)
        ))
    }

    private func reply(_ id: String) -> ConversationItem {
        .assistant(AssistantTurn(
            id: id, turn: 0, step: 0, text: "answer", reasoning: "thinking",
            complete: true, at: Date(timeIntervalSince1970: 0)
        ))
    }

    func testExactRowIDWins() {
        // reply 同时带来过程段 process-a2 与正文行 a2；两个 id 各自命中自己那一行。
        let rows = TranscriptLayout.rows([reply("a2")], turnEnds: [])
        XCTAssertEqual(TranscriptLayout.anchorRowId(for: "process-a2", in: rows), "process-a2")
        XCTAssertEqual(TranscriptLayout.anchorRowId(for: "a2", in: rows), "a2")
    }

    func testProcessRowIsRecognizedAfterPrependRenamesItWithoutMatchingTextRow() {
        // 前插一条更早的思考后两段并成一段，段 id 从 process-a2 变成 process-a1。
        let merged = TranscriptLayout.rows([thought("a1"), reply("a2")], turnEnds: [])
        XCTAssertEqual(TranscriptLayout.anchorRowId(for: "process-a2", in: merged), "process-a1")
        // 同源的正文行 a2 还在：正文锚不能跑去找过程段，仍要命中正文行。
        XCTAssertEqual(TranscriptLayout.anchorRowId(for: "a2", in: merged), "a2")
    }

    func testMissingAnchorIsNil() {
        let rows = TranscriptLayout.rows([thought("a1")], turnEnds: [])
        XCTAssertNil(TranscriptLayout.anchorRowId(for: "process-a9", in: rows))
        XCTAssertNil(TranscriptLayout.anchorRowId(for: "u9", in: rows))
    }
}

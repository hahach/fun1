/// Images a message refers to but does not carry.
///
/// A history page names its images: `session/attachment` holds the bytes and
/// the event log holds only an id. The app joins the reference to the fetch
/// and decode; these tests cover that path.
///
/// The `session/attachment` shape below is measured, not invented — it is what
/// a live dsh answered for a real image in a real session.

import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import Rowel

private extension AttachmentTests {
    static func reference(_ id: String = "sha256:a") -> ImageAttachment {
        ImageAttachment(
            id: id,
            mediaType: "image/png",
            bytes: 66594,
            width: Int(sourcePixels),
            height: Int(sourcePixels * 0.75)
        )
    }
}

/// A transport that answers `session/attachment`, counts the asking, and can
/// be made slow enough that concurrent callers actually overlap.
private actor CountingTransport: CallOnlyTransport {
    private(set) var calls = 0
    private(set) var peak = 0
    private(set) var started: [String] = []
    private var active = 0
    private let data: String
    private let delay: Duration

    init(base64 data: String, delay: Duration = .zero) {
        self.data = data
        self.delay = delay
    }

    func call(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        active += 1
        peak = max(peak, active)
        started.append(payload.path("request", "attachment", "attachmentId")?.stringValue ?? "?")
        defer { active -= 1 }
        if delay != .zero { try? await Task.sleep(for: delay) }
        guard method == "session/attachment" else {
            throw CallError(code: "not-found", message: "no script for \(method)", details: .null)
        }
        calls += 1
        return .object([
            "attachment": .object([
                "attachmentId": payload.path("request", "attachment", "attachmentId") ?? .null,
                "mediaType": .string("image/png"),
                "bytes": .number(66594),
                "name": .string("uber_cover.jpg"),
            ]),
            "data": .string(data),
        ])
    }
}

/// A transport that holds every attachment fetch at an explicit gate so a test
/// can cancel queued work while the two active slots are provably still busy.
private actor GatedAttachmentTransport: CallOnlyTransport {
    private(set) var calls = 0
    private(set) var started: [String] = []
    private let data: String
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(base64 data: String) {
        self.data = data
    }

    func release() {
        open = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    private func waitForRelease() async {
        if open { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if open {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func call(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        started.append(payload.path("request", "attachment", "attachmentId")?.stringValue ?? "?")
        await waitForRelease()
        guard method == "session/attachment" else {
            throw CallError(code: "not-found", message: "no script for \(method)", details: .null)
        }
        calls += 1
        return .object([
            "attachment": .object([
                "attachmentId": payload.path("request", "attachment", "attachmentId") ?? .null,
                "mediaType": .string("image/png"),
                "bytes": .number(66594),
                "name": .string("uber_cover.jpg"),
            ]),
            "data": .string(data),
        ])
    }
}

final class AttachmentTests: XCTestCase {
    /// The pixel width of the test photo, standing in for something off a camera.
    private static let sourcePixels: CGFloat = 1200

    /// A real PNG at a known pixel size. Scale 1 so points and pixels agree and
    /// the assertions below are about the decode, not about the test device.
    private static func png() -> String {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let size = CGSize(width: sourcePixels, height: sourcePixels * 0.75)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return image.pngData()!.base64EncodedString()
    }

    /// A tiny PNG for cache/cancellation tests where the pixels do not matter.
    private static func smallPng() -> String {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return image.pngData()!.base64EncodedString()
    }

    @MainActor
    func testAReferencedImageIsFetchedAndDecoded() async throws {
        let transport = CountingTransport(base64: AttachmentTests.png())
        let loader = AttachmentLoader(harness: Harness(transport: transport), sessionId: "session-1")
        let id = "sha256:125788fcf3572ebc4adcb18361a966c8073d5a152563395b6e9814057dcd8809"

        XCTAssertNil(loader.thumbnail(id), "nothing is fetched before something needs to draw it")
        await loader.load(AttachmentTests.reference(id), side: 56)

        XCTAssertNotNil(loader.thumbnail(id), "the placeholder is only correct until the bytes arrive")
    }

    @MainActor
    func testTheThumbnailIsSmallerThanTheImage() async throws {
        let transport = CountingTransport(base64: AttachmentTests.png())
        let loader = AttachmentLoader(harness: Harness(transport: transport), sessionId: "session-1")
        await loader.load(AttachmentTests.reference(), side: 56)

        // A phone that keeps full-size photos to fill 56-point squares runs out
        // of memory on a conversation with a handful of them. `UIImage(cgImage:)`
        // is scale 1, so `size` here is in pixels.
        let thumbnail = try XCTUnwrap(loader.thumbnail("sha256:a"))
        let longest = max(thumbnail.size.width, thumbnail.size.height)
        XCTAssertLessThan(longest, AttachmentTests.sourcePixels,
                          "the decode produced the original, not a thumbnail")
        XCTAssertLessThanOrEqual(longest, 56 * UITraitCollection.current.displayScale,
                                 "the thumbnail is larger than the square it fills")
    }

    @MainActor
    func testTheSameImageIsAskedForOnce() async throws {
        let transport = CountingTransport(base64: AttachmentTests.png())
        let loader = AttachmentLoader(harness: Harness(transport: transport), sessionId: "session-1")

        // A transcript redraws constantly; scrolling past one photo must not
        // re-fetch it every frame.
        await loader.load(AttachmentTests.reference(), side: 56)
        await loader.load(AttachmentTests.reference(), side: 56)
        await loader.load(AttachmentTests.reference(), side: 56)

        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
    }

    /// The reference shape the parser has to recognise, measured off a live dsh.
    @MainActor
    func testHistoryCarriesTheIdAndNoBytes() throws {
        let conversation = Conversation(sessionId: "session-1")
        conversation.apply(event: .object([
            "type": .string("user/message"),
            "seq": .number(12),
            // `data` is the message itself, verified against a live dsh.
            "data": .object([
                "id": .string("m1"),
                "source": .object(["kind": .string("user")]),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("look at this")]),
                    .object([
                        "type": .string("image"),
                        "attachment": .object([
                            "attachmentId": .string("sha256:abc"),
                            "mediaType": .string("image/png"),
                            "bytes": .number(66594),
                            "width": .number(1200),
                            "height": .number(900),
                        ]),
                    ]),
                ]),
            ]),
        ]))

        guard case .user(let turn)? = conversation.items.last else {
            return XCTFail("the message did not land as a user turn")
        }
        XCTAssertEqual(turn.images.map(\.id), ["sha256:abc"])
        XCTAssertNil(turn.images.first?.base64, "the bytes stay on the Mac until asked for")
    }

    @MainActor
    func testOverlappingRequestsForOneImageStillFetchOnce() async throws {
        // The sequential version above proves less than its name suggests: by
        // the time the second call runs the first has finished, so the cache
        // answers and the in-flight guard is never exercised. Slow the
        // transport down and start them together.
        let transport = CountingTransport(base64: AttachmentTests.png(), delay: .milliseconds(120))
        let loader = AttachmentLoader(harness: Harness(transport: transport), sessionId: "session-1")

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask { @MainActor in await loader.load(AttachmentTests.reference(), side: 56) }
            }
        }

        let calls = await transport.calls
        XCTAssertEqual(calls, 1, "six thumbs of the same photo is still one photo")
        XCTAssertNotNil(loader.thumbnail("sha256:a"))
    }

    @MainActor
    func testOnlyTwoImagesAreInTheAirAtOnce() async throws {
        // This number is what bounds memory, not the thumbnail cache: each
        // fetch holds a whole encoded photo while it decodes, and a fast scroll
        // through a conversation full of them would otherwise start one per
        // thumb that appears.
        let transport = CountingTransport(base64: AttachmentTests.png(), delay: .milliseconds(120))
        let loader = AttachmentLoader(harness: Harness(transport: transport), sessionId: "session-1")

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask { @MainActor in await loader.load(AttachmentTests.reference("sha256:\(index)"), side: 56) }
            }
        }

        let peak = await transport.peak
        let calls = await transport.calls
        XCTAssertEqual(calls, 8, "eight distinct photos are eight fetches")
        XCTAssertLessThanOrEqual(peak, 2, "but never more than two of them at a time")
    }

    @MainActor
    func testCancellingAQueuedLoadRemovesItFromTheQueue() async throws {
        let transport = GatedAttachmentTransport(base64: AttachmentTests.smallPng())
        let loader = AttachmentLoader(harness: Harness(transport: transport), sessionId: "session-1")
        let first = Task { @MainActor in await loader.load(AttachmentTests.reference("sha256:first"), side: 56) }
        let second = Task { @MainActor in await loader.load(AttachmentTests.reference("sha256:second"), side: 56) }
        for _ in 0..<200 {
            if await transport.started.count >= 2 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let active = await transport.started.count
        XCTAssertEqual(active, 2, "both slots are held and gated in the transport")

        let queued = Task { @MainActor in await loader.load(AttachmentTests.reference("sha256:queued"), side: 56) }
        let later = Task { @MainActor in await loader.load(AttachmentTests.reference("sha256:later"), side: 56) }
        // Let both queued loads reach the wait queue while first/second are still gated.
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(30))
        queued.cancel()
        // Let the cancellation handler remove the queued waiter before slots are released.
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(30))

        await transport.release()
        await first.value
        await second.value
        await queued.value
        await later.value

        let started = await transport.started
        XCTAssertEqual(started.count, 3)
        XCTAssertFalse(started.contains("sha256:queued"), "a cancelled waiter must not take a slot or fetch")
        XCTAssertTrue(started.contains("sha256:later"), "the visible image behind it gets the next slot")
        XCTAssertNil(loader.thumbnail("sha256:queued"))
        XCTAssertNotNil(loader.thumbnail("sha256:later"))
    }

    @MainActor
    func testCancellingADownloadDoesNotStoreTheThumbnail() async throws {
        let transport = CountingTransport(base64: AttachmentTests.smallPng(), delay: .milliseconds(150))
        let loader = AttachmentLoader(harness: Harness(transport: transport), sessionId: "session-1")
        let slow = Task { @MainActor in await loader.load(AttachmentTests.reference("sha256:slow"), side: 56) }
        for _ in 0..<100 {
            if await transport.started.count >= 1 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        slow.cancel()
        await slow.value
        XCTAssertNil(loader.thumbnail("sha256:slow"), "a cancelled load must not cache its thumbnail")

        // The cancelled fetch must also give its slot back.
        await loader.load(AttachmentTests.reference("sha256:next"), side: 56)
        XCTAssertNotNil(loader.thumbnail("sha256:next"))
    }

    @MainActor
    func testThumbnailCacheEvictsLeastRecentlyUsed() async {
        let transport = CountingTransport(base64: AttachmentTests.smallPng())
        let loader = AttachmentLoader(harness: Harness(transport: transport), sessionId: "session-1")
        let limit = AttachmentLoader.thumbnailLimit
        for index in 0..<limit {
            await loader.load(AttachmentTests.reference("sha256:\(index)"), side: 32)
        }
        XCTAssertNotNil(loader.thumbnail("sha256:0"))
        // Reading 0 makes 1 the least recently used entry.
        _ = loader.thumbnail("sha256:0")
        await loader.load(AttachmentTests.reference("sha256:\(limit)"), side: 32)
        XCTAssertNotNil(loader.thumbnail("sha256:0"), "recently read thumbnail survives")
        XCTAssertNil(loader.thumbnail("sha256:1"), "least recently used thumbnail is evicted")
        XCTAssertNotNil(loader.thumbnail("sha256:\(limit)"), "the new thumbnail is kept")
        let calls = await transport.calls
        XCTAssertEqual(calls, limit + 1)
    }
}

/// The bytes behind an image a message refers to.
///
/// A history page names its images rather than carrying them: the event log
/// holds an `attachmentId` and the size, and the pixels stay on the Mac. That
/// is the right trade for a phone — one full-size photo is larger than the
/// entire rest of a long conversation, and scrolling back would pay for it
/// again on every page — but it means a reference on its own draws nothing.
/// This is the other half: ask for the bytes when something is actually about
/// to put them on screen.
///
/// What it keeps is the *thumbnail*, never the photo. A 12-megapixel image
/// decoded whole is around 48 MB of bitmap to fill a 56-point square, and a
/// conversation with a handful of them would be the largest thing in the app
/// by an order of magnitude. ImageIO downsamples while decoding, so the full
/// resolution never exists in this process at all.

import Foundation
import Observation

/// The log reference is too old or too sparse for dsh's validated request.
/// Callers log this instead of sending zeroes to the gateway.
public enum AttachmentRequestError: LocalizedError {
    case incompleteReference(String)

    public var errorDescription: String? {
        switch self {
        case .incompleteReference(let id):
            return "附件引用缺 bytes/width/height，跳过请求：\(id)"
        }
    }
}
#if canImport(UIKit)
import ImageIO
import UIKit
#endif

#if canImport(UIKit)

/// Loads and remembers the thumbnails for one conversation's attachments.
@MainActor
@Observable
public final class AttachmentLoader {
    private let harness: Harness
    private let sessionId: String
    /// Thumbnails already decoded, by attachment id.
    private var thumbnails: [String: UIImage] = [:]
    /// Insertion/access order for the thumbnail cache, least recent first.
    @ObservationIgnored private var thumbnailOrder: [String] = []
    /// 最多留这么多张缩略图（单张约 115 KB，60 张约 7 MB），超出按 LRU 淘汰。
    static let thumbnailLimit = 60
    /// Ids being fetched, so a redraw mid-flight does not ask twice.
    private var inflight: Set<String> = []
    /// Fetches actually running, as opposed to awaiting a turn.
    private var running = 0
    /// Callers holding a place in the queue, oldest first.
    private var waiting: [Waiter] = []

    /// A queued caller waiting for a slot. Mutated on the main actor only.
    private final class Waiter: @unchecked Sendable {
        var continuation: CheckedContinuation<Bool, Never>?
    }

    /// How many images may be in the air at once.
    ///
    /// A fetch holds the whole encoded photo while it decodes — several
    /// megabytes each — and
    /// scrolling fast through a conversation full of them starts a task per
    /// thumb that appears. The thumbnails that come out are tiny; the pile of
    /// originals in flight on the way there is not, and on a phone that is how
    /// an app gets killed rather than slowed. The thumbnail cache itself is
    /// capped separately by `thumbnailLimit`.
    private static let concurrent = 2

    /// - Parameters:
    ///   - harness: the machine holding the bytes.
    ///   - sessionId: the conversation the ids belong to.
    public init(harness: Harness, sessionId: String) {
        self.harness = harness
        self.sessionId = sessionId
    }

    /// The thumbnail for an attachment, if it has been fetched.
    /// - Parameter id: the attachment id from the message.
    /// - Returns: the decoded thumbnail, or nil when it is not here yet.
    public func thumbnail(_ id: String) -> UIImage? {
        guard let image = thumbnails[id] else { return nil }
        touch(id)
        return image
    }

    /// Fetch and decode one attachment, once.
    ///
    /// Fetch failure stays silent on purpose: the placeholder says enough, and
    /// an error badge in every row would be noise. For dsh an incomplete
    /// reference would fail validation at the gateway, so it is logged;
    /// myAILab reads by attachment id and accepts references without bytes or
    /// dimensions.
    /// - Parameters:
    ///   - image: the full attachment reference from the message.
    ///   - side: the point size the thumbnail is drawn at.
    public func load(_ image: ImageAttachment, side: CGFloat) async {
        let sparseAllowed = (harness.transport as? any RowelTransport)?.connectionKind == .myAILab
        // myAILab 按 id 回读，bytes/width/height 都可缺（D1 §7.4）；dsh 网关
        // 要求三者齐全，缺了就记录原日志并跳过，不发送零值。
        if !sparseAllowed {
            guard image.bytes != nil, image.width != nil, image.height != nil else {
                Diagnostics.shared.log(.warn, "附件", AttachmentRequestError.incompleteReference(image.id).localizedDescription)
                return
            }
        }
        let id = image.id
        if thumbnails[id] != nil || inflight.contains(id) { return }
        inflight.insert(id)
        defer { inflight.remove(id) }
        guard await acquire() else { return }
        defer { release() }
        guard !Task.isCancelled else { return }
        guard let (_, base64) = try? await harness.attachment(sessionId: sessionId, attachment: image),
              !Task.isCancelled,
              let data = Data(base64Encoded: base64) else { return }
        let pixels = side * (UITraitCollection.current.displayScale)
        guard let decoded = await downsample(data, to: pixels),
              !Task.isCancelled else { return }
        store(decoded, for: id)
    }

    /// Wait for one of the two slots.
    ///
    /// The caller keeps waiting rather than being handed back — `load` is
    /// awaited by the view's `.task`, so a thumb that scrolls away has its wait
    /// cancelled with it, and one that stays gets its turn in the order it
    /// asked. Suspending here is what keeps the encoded photos from piling up:
    /// nothing is fetched until there is room to decode it.
    /// Cancellation removes the waiter from the queue so a scrolled-away thumb
    /// does not keep a slot or delay the visible ones.
    private func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if running < Self.concurrent {
            running += 1
            return true
        }
        let waiter = Waiter()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiter.continuation = continuation
                    waiting.append(waiter)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.cancel(waiter)
            }
        }
        guard acquired else { return false }
        if Task.isCancelled {
            // The slot was handed over right as this caller was cancelled; give it back.
            release()
            return false
        }
        return true
        // Resumed means a finishing fetch handed its slot over directly, so
        // `running` already counts this one.
    }

    private func cancel(_ waiter: Waiter) {
        guard let index = waiting.firstIndex(where: { $0 === waiter }) else { return }
        waiting.remove(at: index)
        let continuation = waiter.continuation
        waiter.continuation = nil
        continuation?.resume(returning: false)
    }

    /// Give the slot to whoever has waited longest, or give it up.
    private func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            let waiter = waiting.removeFirst()
            let continuation = waiter.continuation
            waiter.continuation = nil
            continuation?.resume(returning: true)
        }
    }

    /// Insert a thumbnail and evict the least recently used one beyond the limit.
    private func store(_ image: UIImage, for id: String) {
        thumbnails[id] = image
        touch(id)
        while thumbnailOrder.count > Self.thumbnailLimit {
            let oldest = thumbnailOrder.removeFirst()
            thumbnails.removeValue(forKey: oldest)
        }
    }

    /// Mark an id as most recently used.
    private func touch(_ id: String) {
        if let index = thumbnailOrder.firstIndex(of: id) {
            thumbnailOrder.remove(at: index)
        }
        thumbnailOrder.append(id)
    }
}

/// Decode an image at thumbnail size without ever holding it at full size.
/// - Parameters:
///   - data: the encoded image.
///   - pixels: the longest edge to produce, in pixels.
/// - Returns: the thumbnail, or nil when the data is not an image.
private func downsample(_ data: Data, to pixels: CGFloat) async -> UIImage? {
    await Task.detached(priority: .userInitiated) {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(pixels.rounded())),
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }.value
}

#endif

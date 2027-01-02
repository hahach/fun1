/// Shared dsh test helpers: a stream desk that plays dsh's streams, a
/// transport that only answers calls, a ready frame, a recorded fixture
/// loader, and `session/follow` item builders.
///
/// Everything live reaches the app through `HarnessTransport.open` —
/// `$events`, `workspace/follow`, `session/control`,
/// one `session/follow` per conversation. A transport that owns a desk hands
/// out its streams, and the test writes into them what dsh would have said.

import Foundation
@testable import Rowel

/// Anchors `Bundle(for:)` to this test bundle when loading recorded fixtures.
private final class FixtureBundleAnchor: NSObject {}

final class StreamDesk: @unchecked Sendable {
    private struct Opened {
        let endpoint: String
        let args: JSONValue
        let continuation: AsyncThrowingStream<JSONValue, Error>.Continuation
    }

    private let lock = NSLock()
    private var opened: [Opened] = []

    func open(_ endpoint: String, _ args: JSONValue) -> TunnelStream {
        var continuation: AsyncThrowingStream<JSONValue, Error>.Continuation!
        let items = AsyncThrowingStream<JSONValue, Error>(bufferingPolicy: .unbounded) { continuation = $0 }
        let sid = lock.withLock {
            opened.append(Opened(endpoint: endpoint, args: args, continuation: continuation))
            return "\(endpoint)#\(opened.count)"
        }
        return TunnelStream(sid: sid, items: items, cancel: { [continuation] in continuation?.finish() })
    }

    /// How many times `endpoint` has been opened.
    func count(_ endpoint: String) -> Int {
        lock.withLock { opened.filter { $0.endpoint == endpoint }.count }
    }

    /// The arguments of every open of `endpoint`, oldest first.
    func args(_ endpoint: String) -> [JSONValue] {
        lock.withLock { opened.filter { $0.endpoint == endpoint }.map(\.args) }
    }

    /// Deliver one item on the latest stream opened for `endpoint` — for
    /// `session/follow`, the latest one for that session.
    func send(_ endpoint: String, session: String? = nil, _ item: JSONValue) {
        latest(endpoint, session: session)?.continuation.yield(item)
    }

    /// End the latest stream for `endpoint` with a failure.
    func fail(_ endpoint: String, session: String? = nil, code: String) {
        latest(endpoint, session: session)?.continuation.finish(throwing: CallError(code: code, message: code))
    }

    /// End every stream with `disconnected`, as a dropped tunnel does.
    func disconnectAll() {
        let all = lock.withLock { opened }
        for entry in all { entry.continuation.finish(throwing: CallError(code: "disconnected", message: "disconnected")) }
    }

    private func latest(_ endpoint: String, session: String?) -> Opened? {
        lock.withLock {
            opened.last { entry in
                entry.endpoint == endpoint
                    && (session == nil || entry.args.path("request", "address", "sessionId")?.stringValue == session)
            }
        }
    }
}

/// A transport that only answers calls: every stream it is asked for ends at
/// once. A protocol of its own rather than a default on `HarnessTransport`:
/// a default there would let any transport omit `open` and silently get a no-op stream.
protocol CallOnlyTransport: HarnessTransport {}

extension CallOnlyTransport {
    func open(_ endpoint: String, _ args: JSONValue) async -> TunnelStream {
        TunnelStream(sid: endpoint, items: AsyncThrowingStream { $0.finish() }, cancel: {})
    }
}

/// A `session/follow` snapshot, from records.
func snapshot(_ events: [JSONValue], hasMore: Bool = false, projections: JSONValue = .emptyObject) -> JSONValue {
    .object([
        "type": .string("snapshot"),
        "cursor": .number(Double(events.last?["seq"]?.intValue ?? -1)),
        "records": .array(events.map { .object(["type": .string("event"), "event": $0]) }),
        "hasMore": .bool(hasMore),
        "projections": .object(["asOfSeq": .number(Double(events.last?["seq"]?.intValue ?? 0)), "values": projections]),
        "assistantStream": .object(["revision": .number(0)]),
    ])
}

/// A `session/follow` event item.
func eventItem(_ event: JSONValue) -> JSONValue {
    .object(["type": .string("event"), "event": event])
}

/// A recorded dsh answer from `Fixtures/dsh-0.2`.
func fixture(_ name: String) throws -> JSONValue {
    guard let url = Bundle(for: FixtureBundleAnchor.self).url(forResource: name, withExtension: "json") else {
        throw CallError(code: "missing-fixture", message: "no fixture \(name).json in the test bundle")
    }
    return try JSONValue(data: Data(contentsOf: url))
}

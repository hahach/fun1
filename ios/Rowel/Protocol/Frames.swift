/// Wire types from the upstream rowel protocol, kept for reference.
///
/// `CallError` is still constructed locally; `ReadyFrame` and `HarnessInfo`
/// have no current production call site. The app now reaches dsh over the SSH
/// transport, not through a Bridle.

import Foundation

/// A failed call, carrying dsh's `code`, `message`, and `details` fields.
public struct CallError: Error, Equatable, Sendable {
    public let code: String
    public let message: String
    public let details: JSONValue

    public init(code: String, message: String, details: JSONValue = .null) {
        self.code = code
        self.message = message
        self.details = details
    }

    /// The connection went away — before the call was sent (`disconnected`) or
    /// after, while its answer was on the way (`interrupted`). A reconnect is
    /// coming either way, so a read can simply be asked again then.
    public var isConnectionLoss: Bool {
        code == "disconnected" || code == "interrupted"
    }

    /// The call left this device and its answer did not come back, so whether
    /// it took effect is unknown. A write in this state must not be reported as
    /// "didn't send": it may well have, and sending it again would do it twice.
    public var outcomeUnknown: Bool {
        code == "interrupted" || code == "timeout"
    }
}

extension CallError: LocalizedError {
    public var errorDescription: String? { message }
}

extension CallError {
    /// A failure in dsh's shape, `{code, message, details}`.
    init(_ error: JSONValue?, fallback: String) {
        self.init(
            code: error?["code"]?.stringValue ?? "internal",
            message: error?["message"]?.stringValue ?? fallback,
            details: error?["details"] ?? .null
        )
    }
}

/// Which harness an identity fronts, and where that identity lives.
///
/// One Mac can run several identities; this is how a client tells them apart.
/// Optional end to end: a peer that omits it leaves the client without the
/// harness and its home, but changes nothing else.
public struct HarnessInfo: Equatable, Sendable {
    /// The dsh address this identity points at, e.g. `http://127.0.0.1:3081`.
    public let url: String
    /// The `ROWEL_HOME` the identity lives in on the Mac.
    public let home: String

    public init(url: String, home: String) {
        self.url = url
        self.home = home
    }

    /// The port, which is how a person tells instances apart.
    public var port: String? {
        guard let colon = url.lastIndex(of: ":"), colon != url.startIndex else { return nil }
        let digits = url[url.index(after: colon)...].prefix(while: \.isNumber)
        return digits.isEmpty ? nil : String(digits)
    }
}

/// Connection is live; describes the machine and its harness.
public struct ReadyFrame: Sendable {
    public let version: Int
    public let bridle: String
    public let machine: String
    /// Whether the peer holds a signed-in connection to dsh right now.
    public let dshReachable: Bool
    /// Why not, in words a person can act on, when it does not.
    public var detail: String? = nil
    /// dsh's version, when the peer knows it.
    public var dsh: String? = nil
    public let harness: HarnessInfo?
    /// The Mac account's home directory.
    /// dsh has no host-describing method, so the peer sends it in the ready frame.
    public var home: String? = nil
    /// Where this machine can be dialled directly right now, best first.
    ///
    /// `nil` from a peer that does not send it — the client must leave its
    /// known addresses alone. `[]` is different and deliberate: it means the
    /// direct listener is off, and keeping stale addresses would dial a
    /// listener the operator turned off.
    public let direct: [String]?
}

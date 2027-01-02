import Foundation
import XCTest
@testable import Rowel

/// Captures the exact endpoint and args Harness sends so routing and argument
/// shapes are asserted at the wire, not inferred from app state.
private actor SubagentRoutingTransport: CallOnlyTransport {
    private var sent: [(endpoint: String, args: JSONValue)] = []

    func call(_ endpoint: String, _ args: JSONValue) async throws -> JSONValue {
        sent.append((endpoint, args))
        return .emptyObject
    }

    var endpoints: [String] {
        sent.map(\.endpoint)
    }

    func payloads(_ endpoint: String) -> [JSONValue] {
        sent.filter { $0.endpoint == endpoint }.map(\.args)
    }
}

final class SubagentRoutingTests: XCTestCase {
    private let parent = SubagentParent(id: "session-parent", mode: "continuable")

    /// A subagent conversation sends through subagents/prompt, with every field
    /// wrapped in the single `request` argument dsh requires.
    func testPromptWithParentUsesSubagentsPromptRequestShape() async throws {
        let transport = SubagentRoutingTransport()
        let harness = Harness(transport: transport)
        let zone = TimeZone.current.identifier
        let image = PromptImage(mediaType: "image/png", base64: "iVBORw0KGgo=", name: "shot.png")

        try await harness.prompt(
            sessionId: "child-session",
            requestId: "request-1",
            text: "hello",
            images: [image],
            steer: true,
            parent: parent
        )

        let endpoints = await transport.endpoints
        XCTAssertEqual(endpoints, ["subagents/prompt"])
        let sent = await transport.payloads("subagents/prompt")
        let expected: JSONValue = .object([
            "request": .object([
                "requestId": .string("request-1"),
                "childSessionId": .string("child-session"),
                "delivery": .string("steer"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("hello")]),
                    .object([
                        "type": .string("image"),
                        "mediaType": .string("image/png"),
                        "data": .string("iVBORw0KGgo="),
                        "name": .string("shot.png"),
                    ]),
                ]),
                "clientTimeZone": .string(zone),
            ]),
        ])
        XCTAssertEqual(sent, [expected])
        let ordinary = await transport.payloads("session/prompt")
        XCTAssertTrue(ordinary.isEmpty, "a parented prompt must not fall back to session/prompt")
    }

    /// A normal conversation still sends session/prompt with the session fields.
    func testPromptWithoutParentUsesSessionPromptRequestShape() async throws {
        let transport = SubagentRoutingTransport()
        let harness = Harness(transport: transport)
        let zone = TimeZone.current.identifier

        try await harness.prompt(
            sessionId: "session-1",
            requestId: "request-2",
            text: "hello",
            steer: false
        )

        let endpoints = await transport.endpoints
        XCTAssertEqual(endpoints, ["session/prompt"])
        let sent = await transport.payloads("session/prompt")
        let expected: JSONValue = .object([
            "request": .object([
                "requestId": .string("request-2"),
                "sessionId": .string("session-1"),
                "mode": .string("queue"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("hello")]),
                ]),
                "clientTimeZone": .string(zone),
            ]),
        ])
        XCTAssertEqual(sent, [expected])
    }

    /// Cancelling a subagent calls subagents/interruptByUser with the child id
    /// as a plain top-level argument, not wrapped in request.
    func testCancelWithParentUsesInterruptByUserShape() async throws {
        let transport = SubagentRoutingTransport()
        let harness = Harness(transport: transport)

        try await harness.cancel(sessionId: "child-session", parent: parent)

        let endpoints = await transport.endpoints
        XCTAssertEqual(endpoints, ["subagents/interruptByUser"])
        let sent = await transport.payloads("subagents/interruptByUser")
        let expected: JSONValue = .object(["childSessionId": .string("child-session")])
        XCTAssertEqual(sent, [expected])
        let ordinary = await transport.payloads("session/cancel")
        XCTAssertTrue(ordinary.isEmpty, "a parented cancel must not fall back to session/cancel")
    }

    /// A normal conversation still cancels through session/cancel.
    func testCancelWithoutParentUsesSessionCancelShape() async throws {
        let transport = SubagentRoutingTransport()
        let harness = Harness(transport: transport)

        try await harness.cancel(sessionId: "session-1")

        let endpoints = await transport.endpoints
        XCTAssertEqual(endpoints, ["session/cancel"])
        let sent = await transport.payloads("session/cancel")
        let expected: JSONValue = .object(["request": .object(["sessionId": .string("session-1")])])
        XCTAssertEqual(sent, [expected])
    }

    /// DSH rejects generic session/selectModel for origin=subagent; a
    /// continuable child uses the subagent-specific endpoint.
    func testSelectModelWithParentUsesSubagentsEndpointShape() async throws {
        let transport = SubagentRoutingTransport()
        let harness = Harness(transport: transport)
        let option = ModelOption(provider: "acme", providerName: "Acme", model: "m1", name: "Model One")

        try await harness.selectModel(
            sessionId: "child-session",
            option: option,
            reasoningEffort: "high",
            parent: parent
        )

        let endpoints = await transport.endpoints
        XCTAssertEqual(endpoints, ["subagents/selectModelByUser"])
        let sent = await transport.payloads("subagents/selectModelByUser")
        let expected: JSONValue = .object([
            "request": .object([
                "childSessionId": .string("child-session"),
                "provider": .string("acme"),
                "model": .string("m1"),
                "reasoningEffort": .string("high"),
            ]),
        ])
        XCTAssertEqual(sent, [expected])
        let ordinary = await transport.payloads("session/selectModel")
        XCTAssertTrue(ordinary.isEmpty, "a parented model selection must not fall back to session/selectModel")
    }

    /// An ordinary conversation still selects through session/selectModel.
    func testSelectModelWithoutParentUsesSessionEndpointShape() async throws {
        let transport = SubagentRoutingTransport()
        let harness = Harness(transport: transport)
        let option = ModelOption(provider: "acme", providerName: "Acme", model: "m1", name: "Model One")

        try await harness.selectModel(sessionId: "session-1", option: option)

        let endpoints = await transport.endpoints
        XCTAssertEqual(endpoints, ["session/selectModel"])
        let sent = await transport.payloads("session/selectModel")
        let expected: JSONValue = .object([
            "request": .object([
                "sessionId": .string("session-1"),
                "provider": .string("acme"),
                "model": .string("m1"),
            ]),
        ])
        XCTAssertEqual(sent, [expected])
    }
}

import XCTest
@testable import Rowel

/// The host's machine-wide catalog is `models/catalog`. Session-scoped
/// `session/modelCatalog` was removed by DSH 0.3.0-rc.4; calling it
/// returned 404, left the catalog nil, and made the composer chip fall back
/// to a stale remembered model.
private actor ModelCatalogTransport: CallOnlyTransport {
    private var sent: [(endpoint: String, args: JSONValue)] = []
    private let catalog: JSONValue
    private let projection: JSONValue

    init(catalog: JSONValue, projection: JSONValue = .object(["values": .emptyObject])) {
        self.catalog = catalog
        self.projection = projection
    }

    func call(_ endpoint: String, _ args: JSONValue) async throws -> JSONValue {
        sent.append((endpoint, args))
        switch endpoint {
        case "models/catalog":
            return catalog
        case "session/projections":
            return projection
        default:
            throw CallError(code: "not-found", message: "unexpected endpoint \(endpoint)", details: .null)
        }
    }

    var endpoints: [String] { sent.map(\.endpoint) }
}

final class ModelCatalogEndpointTests: XCTestCase {
    private let catalog: JSONValue = .object([
        "default": .object([
            "provider": .string("acme"),
            "model": .string("m1"),
            "reasoningEffort": .string("high"),
        ]),
        "routableProviders": .array([.string("acme")]),
        "groups": .array([
            .object([
                "id": .string("acme"),
                "name": .string("Acme"),
                "models": .array([
                    .object([
                        "id": .string("m1"),
                        "name": .string("Model One"),
                        "reasoning": .object([
                            "efforts": .array([
                                .object(["id": .string("low"), "name": .string("Low")]),
                                .object(["id": .string("high"), "name": .string("High")]),
                            ]),
                            "defaultEffort": .string("high"),
                        ]),
                    ]),
                ]),
            ]),
        ]),
        "failures": .array([]),
    ])

    private let projection: JSONValue = .object([
        "values": .object([
            "modelSelection": .object([
                "next": .object([
                    "provider": .string("acme"),
                    "model": .string("m1"),
                    "reasoningEffort": .string("high"),
                ]),
            ]),
        ]),
    ])

    func testConversationModelsUseModelsCatalogAndSessionSelection() async throws {
        let transport = ModelCatalogTransport(catalog: catalog, projection: projection)
        let harness = Harness(transport: transport)

        let models = try await harness.models(sessionId: "session-1")

        let endpoints = await transport.endpoints
        XCTAssertEqual(Set(endpoints), Set(["models/catalog", "session/projections"]))
        XCTAssertFalse(endpoints.contains("session/modelCatalog"))
        XCTAssertEqual(models.options.map(\.id), ["acme/m1"])
        XCTAssertEqual(models.current?.provider, "acme")
        XCTAssertEqual(models.current?.model, "m1")
        XCTAssertEqual(models.current?.name, "Model One")
        XCTAssertEqual(models.currentEffort, "high")
        XCTAssertEqual(models.defaultOption?.model, "m1")
        XCTAssertEqual(models.efforts(for: models.current!).map(\.id), ["low", "high"])
    }

    func testMachineModelsUseModelsCatalogOnly() async throws {
        let transport = ModelCatalogTransport(catalog: catalog, projection: projection)
        let harness = Harness(transport: transport)

        let models = try await harness.machineModels()

        let endpoints = await transport.endpoints
        XCTAssertEqual(endpoints, ["models/catalog"])
        XCTAssertEqual(models.options.count, 1)
        XCTAssertEqual(models.defaultOption?.provider, "acme")
        XCTAssertEqual(models.defaultOption?.model, "m1")
    }
}

/// What the model catalog says is in use and what its levels are.
///
/// The session may not have named a model yet (a fresh session), may name one
/// the catalog no longer lists, or may name a synthetic selection that matches
/// a catalog entry only by provider and model. These are the cases where the
/// menu's "in use" line and effort levels are not obvious.

import XCTest
@testable import Rowel

final class ModelCatalogTests: XCTestCase {
    private let flash = ModelOption(provider: "commandcode", providerName: "Command Code", model: "deepseek/deepseek-v4.1-flash-fast", name: "DeepSeek V4.1 Flash Fast")
    private let pro = ModelOption(provider: "commandcode", providerName: "Command Code", model: "deepseek/deepseek-v4-pro", name: "DeepSeek V4 Pro")
    private let sol = ModelOption(provider: "commandcode", providerName: "Command Code", model: "gpt-5.6-sol", name: "GPT-5.6 Sol")
    private let kimi = ModelOption(provider: "commandcode", providerName: "Command Code", model: "moonshotai/Kimi-K2.5", name: "Kimi K2.5")

    private func levels(_ ids: String...) -> [ReasoningEffort] {
        ids.map { ReasoningEffort(id: $0, name: $0.capitalized) }
    }

    private func catalog(current: ModelOption?, effort: String?, defaults: [String: String] = [:], defaultOption: ModelOption? = nil) -> ModelCatalog {
        ModelCatalog(
            current: current,
            options: [flash, pro, sol, kimi],
            failures: [],
            efforts: [
                flash.id: levels("low", "high", "max"),
                pro.id: levels("high", "max"),
                sol.id: levels("low", "medium", "high", "xhigh", "max"),
            ],
            defaultEfforts: defaults,
            currentEffort: effort,
            defaultOption: defaultOption
        )
    }

    func testNoSessionSelectionUsesMachineDefaultModelAndEffort() {
        // A freshly created session has no modelSelection yet. The strength
        // menu must still show the machine default's levels and check its own
        // default rather than claiming the model cannot reason.
        let fresh = catalog(
            current: nil,
            effort: nil,
            defaults: [flash.id: "max"],
            defaultOption: flash
        )
        XCTAssertEqual(fresh.effectiveCurrent, flash)
        XCTAssertEqual(fresh.efforts(for: fresh.effectiveCurrent!).map(\.id), ["low", "high", "max"])
        XCTAssertEqual(fresh.displayedEffort, "max")

        let withSession = catalog(current: pro, effort: "high", defaults: [flash.id: "max"], defaultOption: flash)
        XCTAssertEqual(withSession.effectiveCurrent, pro, "an existing session keeps its own model")
        XCTAssertEqual(withSession.displayedEffort, "high")
    }

    func testMachineCatalogFixtureParsesCurrentAndEffortLevels() throws {
        let raw = try fixture("model-catalog").path("result", "value") ?? .null
        let catalog = Harness.catalog(raw, current: nil)
        XCTAssertEqual(
            catalog.options.map(\.id),
            ["deepseek-official/deepseek-flash", "deepseek-official/deepseek-v4-pro"]
        )
        let current = try XCTUnwrap(catalog.current)
        XCTAssertEqual(current.provider, "deepseek-official")
        XCTAssertEqual(current.model, "deepseek-flash")
        XCTAssertEqual(current.name, "DeepSeek-V41-Flash")
        XCTAssertEqual(catalog.defaultOption, current)
        XCTAssertEqual(catalog.efforts(for: current).map(\.id), ["off", "low", "high", "max"])
        XCTAssertEqual(catalog.defaultEffort(for: current), "high")
        XCTAssertEqual(catalog.effectiveCurrent, current)
        XCTAssertEqual(catalog.displayedEffort, "high")
    }

    func testSyntheticCurrentMatchingCatalogResolvesToCatalogEntry() {
        // A synthetic selection carries only provider/model until matched with
        // the catalog's option list; same id restores the full catalog entry.
        let synthetic = ModelOption(provider: flash.provider, providerName: flash.provider, model: flash.model, name: flash.model)
        let withSyntheticCurrent = catalog(current: synthetic, effort: nil, defaults: [flash.id: "max"], defaultOption: flash)
        XCTAssertEqual(withSyntheticCurrent.effectiveCurrent, flash)
        XCTAssertEqual(withSyntheticCurrent.displayedEffort, "max")
    }

    func testCurrentMissingFromCatalogIsKeptWithoutLevels() {
        // The session selected a model the catalog no longer lists. Falling
        // back to the default model would show its levels while the button
        // still submits the unknown selection.
        let removed = ModelOption(provider: "removed-provider", providerName: "Removed", model: "gone-model", name: "Gone")
        let withRemovedCurrent = catalog(current: removed, effort: "high", defaults: [flash.id: "max"], defaultOption: flash)
        XCTAssertEqual(withRemovedCurrent.effectiveCurrent, removed)
        XCTAssertTrue(withRemovedCurrent.efforts(for: removed).isEmpty)
        XCTAssertNil(withRemovedCurrent.displayedEffort)
    }

    func testCurrentMissingFromRecordedCatalogIsKept() throws {
        let raw = try fixture("model-catalog").path("result", "value") ?? .null
        let catalog = Harness.catalog(raw, current: .object([
            "provider": .string("old-provider"),
            "model": .string("retired-model"),
            "reasoningEffort": .string("high"),
        ]))
        let current = try XCTUnwrap(catalog.current)
        XCTAssertEqual(current.provider, "old-provider")
        XCTAssertEqual(current.model, "retired-model")
        XCTAssertEqual(catalog.effectiveCurrent, current)
        XCTAssertNil(catalog.displayedEffort)
    }
}

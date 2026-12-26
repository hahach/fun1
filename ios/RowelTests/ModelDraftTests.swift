/// Choosing a model and its thinking level before anything is sent.
///
/// The sheet used to switch the session the moment a model was tapped, and
/// close. That made the level unreachable for any model the session was not
/// already on — the levels only appear under the model in use. `ModelDraft`
/// holds both choices until Done, and these are the cases where what it holds
/// is not obvious: coming back to the model in use, a level the next model does
/// not offer, and a session that never named a level at all.

import XCTest
@testable import Rowel

final class ModelDraftTests: XCTestCase {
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

    func testTappingAModelChangesNothingUntilDone() {
        var draft = ModelDraft(catalog(current: flash, effort: "high"))
        XCTAssertFalse(draft.changed)

        draft.choose(sol)

        XCTAssertEqual(draft.option, sol)
        XCTAssertTrue(draft.changed)
        XCTAssertEqual(draft.base.current, flash, "the live session is untouched until Done")
    }

    func testALevelPickedUnderTheNewModelTravelsWithIt() {
        var draft = ModelDraft(catalog(current: flash, effort: "high"))
        draft.choose(sol)
        draft.choose(effort: "xhigh")

        XCTAssertEqual(draft.option, sol)
        XCTAssertEqual(draft.effort, "xhigh")
    }

    func testAnotherModelStartsFromItsOwnDefaultNotThePreviousLevel() {
        var draft = ModelDraft(catalog(current: flash, effort: "low", defaults: [pro.id: "max"]))
        draft.choose(pro)
        XCTAssertEqual(draft.effort, "max")

        // No default declared: name no level rather than carry "low" across,
        // which the next model may not even offer.
        draft.choose(sol)
        XCTAssertNil(draft.effort)
    }

    func testComingBackToTheModelInUseRestoresItsLiveLevel() {
        var draft = ModelDraft(catalog(current: flash, effort: "max"))
        draft.choose(sol)
        draft.choose(effort: "medium")
        draft.choose(flash)

        XCTAssertEqual(draft.effort, "max")
        XCTAssertEqual(draft.liveEffort, "max", "the In use line names the level the session is on")
        XCTAssertFalse(draft.changed)
    }

    func testTappingTheChosenModelAgainKeepsTheLevelJustPicked() {
        var draft = ModelDraft(catalog(current: flash, effort: "high"))
        draft.choose(effort: "low")
        draft.choose(flash)

        XCTAssertEqual(draft.effort, "low")
        XCTAssertTrue(draft.changed)
    }

    func testANeverNamedLevelStaysUnnamedInsteadOfShowingTheFirstOne() {
        // No level set must stay unnamed: the sheet must not light a level
        // while the machine sends nothing and the model runs at its own default.
        let draft = ModelDraft(catalog(current: flash, effort: nil))
        XCTAssertNil(draft.effort)
    }

    func testALevelTheModelDoesNotOfferIsNeverHeld() {
        var draft = ModelDraft(catalog(current: pro, effort: "low"))
        XCTAssertNil(draft.effort, "a stale live level outside the model's set is not shown as chosen")
        XCTAssertFalse(draft.changed, "and hiding it is not an edit to send")
        XCTAssertNil(draft.liveEffort, "nor is it named as the level in use")

        draft.choose(effort: "medium")
        XCTAssertNil(draft.effort)

        draft.choose(kimi)
        draft.choose(effort: "high")
        XCTAssertNil(draft.effort, "a model without levels takes none")
    }

    func testNoSessionModelMeansNothingToSendYet() {
        var draft = ModelDraft(catalog(current: nil, effort: nil))
        XCTAssertFalse(draft.changed)
        draft.choose(effort: "high")
        XCTAssertNil(draft.effort)

        draft.choose(kimi)
        XCTAssertTrue(draft.changed)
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
        let draft = ModelDraft(catalog)
        XCTAssertEqual(draft.option, current)
        XCTAssertNil(draft.effort, "还没选过档位；显示的默认档不算改动")
        XCTAssertFalse(draft.changed)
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
        var draft = ModelDraft(withRemovedCurrent)
        XCTAssertEqual(draft.option, removed)
        XCTAssertNil(draft.effort)
        XCTAssertFalse(draft.changed)
        draft.choose(effort: "high")
        XCTAssertNil(draft.effort, "unknown model has no offered levels to select")
        XCTAssertFalse(draft.changed)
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

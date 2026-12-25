import Foundation
import Testing
@testable import CmuxNextDaemon

/// The reaction classifier on the `chief.engine.*` wire (a416): `engine` carries what the brain resolved
/// (this Chief's engine.json over the person's cmux.json), `choice` this Chief's own values, and a set
/// sends `classifier_harness`, `classifier_model`, `classifier_prompt` and `reactions_can_wake`.
struct ChiefEngineClassifierWireTests {
    static func report(_ json: String) throws -> ChiefEngineReport {
        try JSONDecoder().decode(ChiefEngineReport.self, from: Data(json.utf8))
    }

    @Test func theReportCarriesTheResolvedAndTheOwnValues() throws {
        let report = try Self.report("""
        {"engine": {"harness": "claude", "classifier_harness": "claude", "classifier_model": "claude-haiku-5-5",
                    "classifier_prompt": "", "reactions_can_wake": true},
         "choice": {"classifier_model": "claude-sonnet-5-5", "reactions_can_wake": "false"}}
        """)
        #expect(report.engine.classifierHarness == "claude")
        #expect(report.engine.classifierModel == "claude-haiku-5-5")
        #expect(report.engine.classifierPrompt == "")
        #expect(report.engine.reactionsCanWake == true)
        #expect(report.choice.classifierModel == "claude-sonnet-5-5")
        #expect(report.choice.reactionsCanWake == false, "engine.json may hold it as a string")
        #expect(report.choice.classifierHarness == nil)
    }

    @Test func savedSummaryRouteCanBeClearedWhenItsProviderDisappears() throws {
        let older = try Self.report(#"{"engine":{"harness":"claude"}}"#)
        #expect(!older.offered.canResetCompactor)
        let unavailable = try Self.report("""
        {"engine":{"harness":"claude"},"choice":{"compactor_harness":"pi"},
         "offered":{"compactors":[],"canResetCompactor":true}}
        """)
        #expect(unavailable.offered.compactors.isEmpty)
        #expect(unavailable.offered.canResetCompactor)
    }

    @Test func summariesHaveTheirOwnRouteAndOnlyWriteTheirOwnFields() throws {
        let report = try Self.report("""
        {"engine":{"harness":"codex","model":"chat"},"choice":{"compactor_harness":"pi","compactor_model":"morph-ultra/morph-kimik31"},
         "offered":{"compactors":[{"harness":"pi","model":"morph-ultra/morph-kimik31","name":"Kimi K3.1","shortName":"K3.1 · Pi"}]}}
        """)
        #expect(report.engine.model == "chat")
        #expect(report.choice.compactorHarness == "pi")
        #expect(report.choice.compactorModel == "morph-ultra/morph-kimik31")
        #expect(report.offered.compactors.first?.model == report.choice.compactorModel)
        #expect(report.offered.compactors.first?.shortName == "K3.1 · Pi")
        if !ChiefControlClient.supportsCompactor {
            // This package can still be built with an older pinned FFI.
            // The matching Rust source tests always assert the positive path.
            #expect(ChiefControlClient.engineSetKeys.isDisjoint(with: ["compactor_harness", "compactor_model", "compactor_speed"]))
            return
        }
        let params = ChiefControlClient.engineSetParams(["compactor_harness": "pi", "compactor_model": "morph-ultra/morph-kimik31",
                                                         "compactor_speed": "default"], chief: "chief_b")
        #expect(params == ["compactor_harness": .string("pi"), "compactor_model": .string("morph-ultra/morph-kimik31"),
                           "compactor_speed": .string("default"), "chief": .string("chief_b")])
    }

    @Test func anOlderBrainHasNone() throws {
        let report = try Self.report(#"{"engine": {"harness": "claude", "model": "claude-opus-5-5"}}"#)
        #expect(report.engine.harness == "claude")
        #expect(report.offered.compactors.isEmpty && report.choice.compactorHarness == nil)
        #expect(report.engine.classifierModel == nil && report.engine.reactionsCanWake == nil)
    }

    @Test func aSetSendsTheClassifierFields() {
        let params = ChiefControlClient.engineSetParams(["classifier_model": "claude-haiku-5-5", "reactions_can_wake": "false",
                                                         "classifier_prompt": "default", "bogus": "x"], chief: "chief_b")
        #expect(params == ["classifier_model": .string("claude-haiku-5-5"), "reactions_can_wake": .string("false"),
                           "classifier_prompt": .string("default"), "chief": .string("chief_b")])
    }
}

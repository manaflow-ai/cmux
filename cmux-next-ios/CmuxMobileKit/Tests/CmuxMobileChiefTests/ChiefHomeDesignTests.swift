import CmuxConversationCore
import CmuxMobileModel
import Foundation
import Testing
#if os(iOS)
import SwiftUI
#endif
@testable import CmuxMobileChief

/// The Home and Chief design pass (verify/design/home-chief/SPEC.md).
@Suite struct ChiefEngineReportDesignTests {
    private func report(_ result: String) throws -> ChiefEngineReport {
        let line = #"{"protocol":"cmux.protocol/2","type":"response","id":"r1","ok":true,"result":"# + result + "}"
        return try ChiefControl.decode(Data(line.utf8), mutation: false)
    }

    @Test func theProviderListIncludesASeparateImageService() throws {
        let known = try report(#"{"engine":{"harness":"codex","compactor_harness":"gemini","auxiliary_harness":"claude"}}"#)
        #expect(ChiefAIProviders(known).named == [.openai, .google, .anthropic])

        // A configurable service could send data elsewhere. Never name a partial list.
        let custom = try report(#"{"engine":{"harness":"codex","compactor_harness":"pi","auxiliary_harness":"claude"}}"#)
        #expect(ChiefAIProviders(custom).named.isEmpty)
    }

    @Test @MainActor func coldSummaryModelsArriveOnceAndNeverReplaceANewerChoice() async throws {
        let cold = try report("""
        {"engine":{"harness":"claude"},"choice":{"compactor_harness":"pi"},
         "offered":{"compactors":[{"harness":"pi","name":"Pi","catalogPending":true},
           {"harness":"pi","model":"direct:morph-ultra/morph-kimik31","name":"Direct"}]}}
        """)
        var ready = cold
        ready.offered.compactors[0].catalogPending = nil
        ready.offered.compactors.append(.init(harness: "pi", model: "provider/worker", name: "Worker"))
        var reads = 0
        let rows = await cold.refreshedSummaryOptions(clock: ImmediateClock()) {
            reads += 1
            // The daemon waits ten seconds before retrying a transient failure.
            return reads <= 3 ? cold : ready
        }
        #expect(reads == 4)
        #expect(rows == ready.offered.compactors)
        var changed = ready
        changed.choice.compactorModel = "direct:morph-ultra/morph-kimik31"
        let stale = await cold.refreshedSummaryOptions(clock: ImmediateClock()) { changed }
        #expect(stale == nil)
        let direct = await changed.refreshedSummaryOptions(clock: ImmediateClock()) {
            Issue.record("a direct profile must not start a model read")
            return ready
        }
        #expect(direct == nil)
        reads = 0
        let empty = await cold.refreshedSummaryOptions(clock: ImmediateClock()) {
            reads += 1
            return cold
        }
        #expect(empty == nil)
        #expect(reads == 4)
    }

    @Test func savedSummaryRouteCanBeClearedWhenItsProviderDisappears() throws {
        let older = try report(#"{"engine":{"harness":"claude"}}"#)
        #expect(!older.offered.canResetCompactor)
        let unavailable = try report("""
        {"engine":{"harness":"claude"},"choice":{"compactor_harness":"pi"},
         "offered":{"compactors":[],"canResetCompactor":true}}
        """)
        #expect(unavailable.offered.compactors.isEmpty)
        #expect(unavailable.offered.canResetCompactor)
    }

    @Test func memoryChoiceAndResetLeaveTheTurnModelAlone() throws {
        let old = try report(#"{"engine":{"harness":"codex"}}"#)
        #expect(old.offered.compactors.isEmpty)
        #expect(old.summarySelection == .automatic)
        let current = try report("""
        {"engine":{"harness":"codex","model":"chat"},"choice":{"compactor_harness":"pi","compactor_model":"direct:morph-ultra/morph-kimik31"},
         "offered":{"compactors":[{"harness":"pi","model":"direct:morph-ultra/morph-kimik31","name":"Kimi K3.1"},
                    {"harness":"private","name":"Hidden","particle":true}]}}
        """)
        let options = current.offered.compactors
        #expect(options.count == 1)
        #expect(options.first?.selection == current.summarySelection)
        #expect(current.summarySelection.fields == ["compactor_harness": "pi", "compactor_model": "direct:morph-ultra/morph-kimik31",
                                                     "compactor_speed": "default"])
        #expect(old.summarySelection.fields == ["compactor_harness": "default", "compactor_model": "default",
                                                 "compactor_speed": "default"])
        #expect(current.engine.model == "chat")
    }

    /// SPEC 2: the Mac's avatar text when its reply has one; today's Macs
    /// send no `avatar` key, so the phone keeps "C" and offers no Avatar row.
    @Test func avatarComesFromTheMacWhenItSendsOne() throws {
        let today = try report(#"{"engine":{"harness":"codex"}}"#)
        #expect(!today.avatarSupported)
        #expect(today.avatar == nil)
        let set = try report(#"{"engine":{"harness":"codex"},"avatar":"🦊"}"#)
        #expect(set.avatarSupported)
        #expect(set.avatar == "🦊")
        let empty = try report(#"{"engine":{"harness":"codex"},"avatar":null}"#)
        #expect(empty.avatarSupported)
        #expect(empty.avatar == nil)
        // A picture's file name is not avatar text.
        #expect(try report(#"{"engine":{},"avatar":"cat.png"}"#).avatar == nil)
        #expect(ChiefEngineReport.avatarText("  AB  ") == "AB")
        // F7: anything that looks like a file is not text.
        for file in ["avatar.png", "Cat.JPG", "me.webp", "pics/a", "x.gif"] {
            #expect(ChiefEngineReport.avatarText(file) == nil)
        }
        #expect(ChiefEngineReport.avatarText(nil) == nil)
        #expect(try report(#"{"engine":{},"avatar":{"picture":"a.png"}}"#).avatar == nil)
        #expect(ChiefEngineReport.avatarText("ABC") == "AB")
    }

    /// The live Codex report of 10-13 (an older Mac): no resolved model.
    static func olderMacCodex() throws -> ChiefEngineReport {
        let line = #"{"protocol":"cmux.protocol/2","type":"response","id":"r1","ok":true,"result":{"engine":{"harness":"codex","model":null,"effort":"high"},"choice":{"harness":"codex","effort":"high"},"recent":[{"harness":"claude","status":"error","ms":177000}],"offered":{"models":[{"id":"default","name":"Default"},{"id":"gpt-6.1-sol","name":"GPT-6.1 Sol"}],"efforts":["low","high"]}}}"#
        return try ChiefControl.decode(Data(line.utf8), mutation: false)
    }

    /// The same Chief on a #20531 Mac.
    static func newMacCodex() throws -> ChiefEngineReport {
        let line = #"{"protocol":"cmux.protocol/2","type":"response","id":"r1","ok":true,"result":{"engine":{"harness":"codex","model":"gpt-6.1-sol","model_is_default":true,"effort":"high"},"choice":{"harness":"codex","effort":"high"},"avatar":null,"recent":[],"offered":{"models":[{"id":"default","name":"Default (GPT-6.1 Sol)","resolves_to":"gpt-6.1-sol"},{"id":"gpt-6.1-sol","name":"GPT-6.1 Sol","catalog_default":true}],"default_model":{"id":"gpt-6.1-sol","name":"GPT-6.1 Sol"},"efforts":["low","high"]}}}"#
        return try ChiefControl.decode(Data(line.utf8), mutation: false)
    }

    /// F1: the #20531 fields decode; the older shape still does.
    @Test func resolvedDefaultDecodes() throws {
        let new = try Self.newMacCodex()
        #expect(new.engine.modelIsDefault == true)
        #expect(new.offered.defaultModel == .init(id: "gpt-6.1-sol", name: "GPT-6.1 Sol"))
        #expect(new.defaultEntry?.resolvesTo == "gpt-6.1-sol")
        #expect(new.resolvedDefaultName == "GPT-6.1 Sol")
        #expect(new.avatarSupported)
        let old = try Self.olderMacCodex()
        #expect(old.engine.modelIsDefault == nil)
        #expect(old.resolvedDefaultName == nil)
        #expect(!old.avatarSupported)
    }

    /// SPEC 4: acpmux's "default" model entry names what it resolves to and
    /// is not listed twice.
    @Test func defaultModelEntryIsSeparate() throws {
        let got = try report(#"{"engine":{"harness":"codex"},"offered":{"models":[{"id":"default","name":"Default (GPT-6.1 Sol)"},{"id":"gpt-6.1-sol","name":"GPT-6.1 Sol"}]}}"#)
        #expect(got.defaultEntry?.name == "Default (GPT-6.1 Sol)")
        #expect(got.pickableModels.map(\.id) == ["gpt-6.1-sol"])
        #expect(got.modelName("gpt-6.1-sol") == "GPT-6.1 Sol")
        #expect(got.modelName("default") == nil)
        #expect(got.modelName(nil) == nil)
    }
}

@Suite struct ChiefAvatarIdentityTests {
    /// SPEC 2: Chief's header avatar is its avatar text, not initials of its name.
    @Test func chiefParticipantUsesAvatarText() {
        let identity = ChiefIdentity(avatar: "🦊")
        #expect(identity.chief.initials == "🦊")
        let wire = ChiefWire(identity: identity)
        let info = wire.info(["id": "c1", "participants": [
            ["id": "user_local", "display_name": "You"],
            ["id": "agent_mux", "display_name": "Chief Of Staff"],
        ]])
        #expect(info?.participants.first { $0.id == "agent_mux" }?.initials == "🦊")
        #expect(ChiefIdentity.standard.chief.initials == "C")
    }

    #if DEBUG
    /// SPEC 7: every seeded reply is later than the message it answers.
    @Test func mockSeedIsInOrder() {
        let messages = ChiefMockScript.history(identity: .standard, now: Date())
        #expect(zip(messages, messages.dropFirst()).allSatisfy { $0.sentAt < $1.sentAt })
    }
    #endif
}

@Suite @MainActor struct ChiefSessionHomeStateTests {
    /// SPEC 1.6: a new Chief with nothing in it doesn't need you.
    @Test func emptyChiefDoesNotWaitOnYou() {
        let session = ChiefSession(backend: ChiefOfflineBackend())
        #expect(!session.needsYou)
        #expect(!session.isWaitingOnYou)
        #expect(session.avatar == "C")
    }

    #if DEBUG
    /// F6: Chief's unseen question shows on the pin and counts as Needs You.
    @Test func unseenQuestionIsNeedsYou() async throws {
        let preferences = ChiefPreferences(defaults: try #require(UserDefaults(suiteName: "chief-seen-\(UUID().uuidString)")))
        let session = ChiefSession(backend: ChiefMockBackend(sleep: { _ in }), preferences: preferences)
        try await waitUntil("Chief's first message") { session.lastMessage != nil }
        #expect(session.isWaitingOnYou)
        #expect(session.needsYou)
        session.markSeen()
        #expect(!session.isWaitingOnYou)
        // QA 2026-10-27: after a relaunch the question seen before stays seen
        // (the marker was in memory only, so every old question came back).
        let relaunched = ChiefSession(backend: ChiefMockBackend(sleep: { _ in }), preferences: preferences)
        try await waitUntil("Chief's first message after a relaunch") { relaunched.lastMessage != nil }
        #expect(!relaunched.isWaitingOnYou)
    }
    #endif
}

#if os(iOS)
@Suite @MainActor struct HomeDesignTests {
    /// SPEC 4: recent turns read as words, never raw ids.
    @Test func recentTurnsAreReadable() {
        let report = ChiefEngineReport(engine: .init(harness: "codex"),
                                       offered: .init(models: [.init(id: "opus", name: "Claude Opus")]))
        var turn = ChiefEngineReport.Turn()
        turn.harness = "claude"
        turn.status = "error"
        turn.ms = 177_000
        turn.tools = 3
        turn.costUSD = 0.04
        #expect(ChiefSettingsView.turnTitle(turn, in: report) == "Claude")
        turn.model = "opus"
        #expect(ChiefSettingsView.turnTitle(turn, in: report) == "Claude Opus")
        #expect(ChiefSettingsView.turnLine(turn) == "Failed · 2 min 57 s · 3 tools · $0.04")
        #expect(ChiefSettingsView.durationText(milliseconds: 45_000) == "45 s")
    }

    /// F1: a #20531 Mac resolves the default; an older Mac gets plain "Default".
    @Test func defaultModelLabelNamesTheModel() throws {
        #expect(ChiefSettingsView.defaultModelLabel(try ChiefEngineReportDesignTests.newMacCodex()) == "Default (GPT-6.1 Sol)")
        // Only `resolves_to` on the entry.
        let entry = ChiefEngineReport(engine: .init(harness: "codex"),
                                      offered: .init(models: [.init(id: "default", name: "Default (GPT-6.1 Sol)", resolvesTo: "gpt-6.1-sol"),
                                                              .init(id: "gpt-6.1-sol", name: "GPT-6.1 Sol")]))
        #expect(ChiefSettingsView.defaultModelLabel(entry) == "Default (GPT-6.1 Sol)")
        // Only `engine.model` with `model_is_default`.
        let resolved = ChiefEngineReport(engine: .init(harness: "claude", model: "opus", modelIsDefault: true),
                                         offered: .init(models: [.init(id: "opus", name: "Claude Opus")]))
        #expect(ChiefSettingsView.defaultModelLabel(resolved) == "Default (Claude Opus)")
        // The 10-13 live report from an older Mac: no name to give.
        let old = try ChiefEngineReportDesignTests.olderMacCodex()
        #expect(ChiefSettingsView.defaultModelLabel(old) == "Default")
        // An older Mac's chosen model is not "the default".
        let chosen = ChiefEngineReport(engine: .init(harness: "claude", model: "opus"),
                                       offered: .init(models: [.init(id: "opus", name: "Claude Opus")]))
        #expect(ChiefSettingsView.defaultModelLabel(chosen) == "Default")
    }

    /// Lucas 2026-12-08: no "Default" item. While no model or effort is chosen the pickers select what
    /// runs (GPT-6.1 Sol, the brain's level); an older Mac that names no model keeps "Default".
    @Test func thePickersSelectWhatRunsWithNoDefaultItem() throws {
        var new = try ChiefEngineReportDesignTests.newMacCodex()
        new.choice.effort = nil
        #expect(new.standingModelID == "gpt-6.1-sol")
        #expect(ChiefSettingsView.modelSelection(new) == "gpt-6.1-sol")
        #expect(new.standingEffort == "high")
        #expect(ChiefSettingsView.effortSelection(new) == "high")
        // A chosen value wins.
        new.choice.model = "gpt-6.2"
        new.choice.effort = "low"
        #expect(ChiefSettingsView.modelSelection(new) == "gpt-6.2")
        #expect(ChiefSettingsView.effortSelection(new) == "low")
        // An older Mac: no model to name, so the Default item stays.
        let old = try ChiefEngineReportDesignTests.olderMacCodex()
        #expect(old.standingModelID == nil)
        #expect(ChiefSettingsView.modelSelection(old) == "default")
        // A resolved model the Mac does not offer to pick has no row to select.
        let unlisted = ChiefEngineReport(engine: .init(harness: "claude", model: "opus", modelIsDefault: true),
                                         offered: .init(models: [.init(id: "sonnet", name: "Claude Sonnet")]))
        #expect(unlisted.standingModelID == nil)
        // An effort the Mac does not offer keeps Default.
        let odd = ChiefEngineReport(engine: .init(harness: "claude", effort: "minimal"), offered: .init(models: [], efforts: ["low", "high"]))
        #expect(odd.standingEffort == nil && ChiefSettingsView.effortSelection(odd) == "default")
    }

    /// F2: no Swift error dumps on the page.
    @Test func errorsAreSentences() {
        struct Weird: Error {}
        #expect(ChiefSettingsView.errorText(Weird(), doing: .change) == "Couldn't save the change. Try again.")
        #expect(ChiefSettingsView.errorText(Weird(), doing: .stop) == "Couldn't stop Chief. Try again.")
        let refused = ChiefControlError(code: "operation.failed", reason: "not_configured", message: "x")
        #expect(ChiefSettingsView.errorText(refused, doing: .change) == refused.description)
        let avatar = ChiefControlError(code: "invalid_avatar", reason: nil, message: "avatar too long: 17")
        #expect(ChiefSettingsView.errorText(avatar, doing: .change) == "Use an emoji or one or two letters.")
        // T45: a Mac's refusal reads as the Mac's own words; the phone adds no rule of its own.
        let forbidden = ChiefControlError(code: "origin.forbidden", reason: nil, message: "Chief's settings are locked on this Mac.")
        #expect(ChiefSettingsView.errorText(forbidden, doing: .change) == "Chief's settings are locked on this Mac.")
        #expect(!forbidden.description.contains("phone"))
    }

    /// F4: the pin's bubble and label lose Markdown like the rows.
    @Test func pinPreviewIsPlain() {
        #expect(plainPreview("Heads up: run `cargo test -p cmux-mobile-link`. **Allow** it?") == "Heads up: run cargo test -p cmux-mobile-link. Allow it?")
    }
}

struct EmptyToolbar: ToolbarContent {
    var body: some ToolbarContent { ToolbarItem { EmptyView() } }
}
#endif

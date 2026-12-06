@testable import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// Aziz, 2026-12-05: "Can't pick a different harness/model family and can't fork chats?"
///
/// The Mac's composer picker lists every harness of its catalog with its models
/// (`ComposerPickers.tsx`): one a remote device can't start shows with the Mac's reason, a pick of
/// another harness's model in a chat that has not started is what its first message starts, and in
/// a started chat it opens a new chat on that harness (`chat.new {harness}`). The phone's picker
/// listed the chat's own harness only. Here the Mac is a real one's catalog (``MacCatalogFixture``):
/// Claude Code and Codex start from a phone, Cursor and Antigravity don't.
@MainActor
@Suite struct HarnessSwitchTests {
    private func chat(_ mac: EmptyChatPickerTests.Mac, harness: String) -> (StartOnSendAgentSource, AgentChatStore) {
        let source = StartOnSendAgentSource(summary: EmptyChatPickerTests.summary(harness), macName: "MacBook Pro", supported: true,
                                            hooks: mac.hooks(harness: harness))
        return (source, AgentChatStore(source: source))
    }

    // MARK: The list

    /// The choices carry every harness the Mac lists, in its order, all startable from a paired
    /// phone: the Web client rule (acpmux `remote.reason`) holds none back.
    @Test func theChoicesListEveryHarnessOfTheMacWithItsReason() throws {
        let catalog = try EmptyChatPickerTests.macCatalog()
        let choices = try #require(AgentNewChatChoices(catalog: catalog, harness: "claude"))
        #expect(Set(choices.harnesses.map(\.id)) == ["claude", "codex", "cursor", "antigravity"])
        #expect(Set(choices.otherHarnesses.map(\.id)) == ["codex", "cursor", "antigravity"])
        #expect(choices.harnesses.first { $0.id == "cursor" }?.unavailableReason == nil)
        #expect(choices.harnesses.first { $0.id == "codex" }?.unavailableReason == nil)
        // Another harness's models are its current releases, by the Mac's names.
        let codex = try #require(choices.harnesses.first { $0.id == "codex" })
        let names = AgentNewChatChoices.models(of: codex).map(\.displayName)
        #expect(names.contains("GPT-6 Luna"))
        #expect(!names.contains("GPT-5.6 Luna"), "an older release is not listed")
    }

    @Test func switchingGoesToEveryHarnessTheMacCanStart() throws {
        let choices = try #require(AgentNewChatChoices(catalog: try EmptyChatPickerTests.macCatalog(), harness: "claude"))
        #expect(choices.switched(to: "codex")?.harness.id == "codex")
        #expect(choices.switched(to: "codex")?.harnesses == choices.harnesses)
        #expect(choices.switched(to: "cursor")?.harness.id == "cursor")
        #expect(choices.switched(to: "antigravity")?.harness.id == "antigravity")
        #expect(choices.switched(to: "nope") == nil)
    }

    // MARK: Before the first message

    /// The bug: an empty Claude tab could not start Codex. Now a pick of Codex's model makes Codex
    /// the chat's harness, its picker shows Codex's choices, and the first message starts Codex on it.
    @Test func anEmptyTabPicksAnotherHarnessModelAndTheFirstMessageStartsIt() async throws {
        let mac = EmptyChatPickerTests.Mac(catalog: try EmptyChatPickerTests.macCatalog(), harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { store.newChatHarness == "claude" && !store.harnessChoices.isEmpty }
        #expect(Set(store.harnessChoices.map(\.id)) == ["claude", "codex", "cursor", "antigravity"])

        store.setHarness("codex", model: "gpt-6-luna")
        try await waitUntil { store.newChatHarness == "codex" }
        #expect(store.currentModelID == "gpt-6-luna")
        #expect(store.currentModelName == "GPT-6 Luna")
        // Codex's own effort option, its levels for that model.
        #expect(store.effortOption?.id == "reasoning_effort")
        #expect(store.models.allSatisfy { $0.id.hasPrefix("gpt-") })
        #expect(store.modes.map(\.id) == ["ask", "read-only", "agent", "agent-full-access"])
        #expect(source.picker?.pickIntents == [.setHarness("codex", model: "gpt-6-luna")])

        store.send(prompt: "Fix the pricing page")
        try await waitUntil { !mac.starts.isEmpty }
        let start = try #require(mac.starts.first)
        #expect(start.harness == "codex")
        #expect(start.model == "gpt-6-luna")
    }

    /// Another harness with no model named: its own start model, and the start names the harness.
    @Test func anotherHarnessWithoutAModelStartsOnItsOwnStartModel() async throws {
        let mac = EmptyChatPickerTests.Mac(catalog: try EmptyChatPickerTests.macCatalog(), harness: "claude")
        let (_, store) = chat(mac, harness: "claude")
        try await waitUntil { store.newChatHarness == "claude" }
        store.setHarness("codex", model: nil)
        try await waitUntil { store.newChatHarness == "codex" }
        #expect(store.currentModelID == "gpt-6-astra")
        store.send(prompt: "Hi")
        try await waitUntil { !mac.starts.isEmpty }
        #expect(mac.starts.first?.harness == "codex")
        #expect(mac.starts.first?.model == nil)
    }

    /// A harness the Mac does not list picks nothing: the chat stays on its own. (Every agent the
    /// Mac lists, cursor included, starts from a paired phone: pairing is its only gate.)
    @Test func aHarnessTheMacDoesNotListPicksNothing() async throws {
        let mac = EmptyChatPickerTests.Mac(catalog: try EmptyChatPickerTests.macCatalog(), harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { store.newChatHarness == "claude" }
        store.setHarness("not-on-this-mac", model: nil)
        try await Task.sleep(for: .milliseconds(50)) // test: a window for a pick of a harness the Mac does not list, which must not come; load only shortens it
        #expect(store.newChatHarness == "claude")
        #expect(source.picker?.pickIntents.isEmpty == true)
    }

    /// Picks made for the chat's own harness don't carry over to another (its models differ).
    @Test func picksForTheOldHarnessDoNotCarryOver() async throws {
        let mac = EmptyChatPickerTests.Mac(catalog: try EmptyChatPickerTests.macCatalog(), harness: "claude")
        let (_, store) = chat(mac, harness: "claude")
        try await waitUntil { store.newChatHarness == "claude" }
        store.setModel("claude-sonnet-5-5")
        store.setHarness("codex", model: "gpt-6-luna")
        try await waitUntil { store.newChatHarness == "codex" }
        store.send(prompt: "Go")
        try await waitUntil { !mac.starts.isEmpty }
        #expect(mac.starts.first == AgentChatStart(harness: "codex", model: "gpt-6-luna",
                                                   effort: mac.starts.first?.effort))
    }

    /// The Mac's answer coming after the switch (the kept copy showed first) keeps the harness picked.
    @Test func theMacsLaterAnswerKeepsTheHarnessPicked() async throws {
        let catalog = try EmptyChatPickerTests.macCatalog()
        let mac = EmptyChatPickerTests.Mac(catalog: catalog, kept: catalog, harness: "claude")
        mac.holdAnswer = true
        let (_, store) = chat(mac, harness: "claude")
        try await waitUntil { store.newChatHarness == "claude" }
        store.setHarness("codex", model: "gpt-6-luna")
        try await waitUntil { store.newChatHarness == "codex" }
        try await waitUntil { mac.answerGate != nil }
        mac.answer()
        try await Task.sleep(for: .milliseconds(50)) // test: a window for the late answer to undo the pick, which must not come; load only shortens it
        #expect(store.newChatHarness == "codex")
        #expect(store.currentModelID == "gpt-6-luna")
    }

    /// Once the chat starts, its harness is the one it started: a late switch is refused in words.
    @Test func aStartingChatRefusesASwitch() async throws {
        let mac = EmptyChatPickerTests.Mac(catalog: try EmptyChatPickerTests.macCatalog(), harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { store.newChatHarness == "claude" }
        store.send(prompt: "Go")
        try await waitUntil { source.phase != .idle }
        store.setHarness("codex", model: nil)
        try await Task.sleep(for: .milliseconds(50)) // test: a window for a start on the late harness, which must not come; load only shortens it
        #expect(mac.starts.allSatisfy { $0.harness != "codex" })
    }

    // MARK: A tab opened on a model

    /// New Agent Chat on another harness's model (a started chat's pick): the new tab's picker shows
    /// that model, and the chat that takes its place gets it.
    @Test func aTabOpenedOnAModelShowsItAndPassesItOn() async throws {
        let catalog = try EmptyChatPickerTests.macCatalog()
        let picker = NewChatPicker(read: {
            let (answers, continuation) = AsyncStream<AgentNewChatChoices?>.makeStream()
            continuation.yield(AgentNewChatChoices(catalog: catalog, harness: "codex"))
            continuation.finish()
            return (kept: nil, answers: answers)
        })
        picker.preset(AgentChatStart(harness: "codex", model: "gpt-6-luna"))
        let source = PendingTabAgentSource(summary: EmptyChatPickerTests.summary("codex"), picker: picker)
        let store = AgentChatStore(source: source)
        try await waitUntil { store.currentModelID != nil }
        #expect(store.newChatHarness == "codex")
        #expect(store.currentModelID == "gpt-6-luna")
        #expect(picker.pickIntents == [.setModel("gpt-6-luna")])
        #expect(picker.chatStart.model == "gpt-6-luna")
        #expect(picker.chatStart.harness == "codex")
    }
}

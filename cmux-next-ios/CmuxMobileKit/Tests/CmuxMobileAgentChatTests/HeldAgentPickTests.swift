#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A started chat's pick of another agent's model is held for the next message, as on the Mac: the
/// picker shows it, a pick of the chat's own model drops it, and the draft stays until it was taken.
@MainActor
@Suite struct HeldAgentPickTests {
    @MainActor final class Sent {
        var starts: [AgentChatStart] = []
        var prompts: [String] = []
        var requests: [String] = []
        var takes = true
    }

    private static let codex = AgentHarnessChoice(id: "codex", name: "Codex", family: "codex", models: [
        AgentModelChoice(id: "gpt-6-luna", name: "GPT-6 Luna", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
    ], defaultModel: "gpt-6-luna")

    private func chat(_ sent: Sent) -> (AgentChatStore, AgentChatSurface) {
        let store = AgentChatStore(source: DisclosureAnimationTests.Silent())
        store.nextFrame = nil
        store.apply(.modelsAvailable([ACPModelInfo(id: "opus", name: "Opus"), ACPModelInfo(id: "sonnet", name: "Sonnet")], current: "opus"))
        store.apply(.batch(SmoothChatTests.turn(0)))
        store.harnessChoices = [AgentHarnessChoice(id: "claude", name: "Claude Code", family: "claude"), Self.codex]
        let surface = AgentChatSurface()
        surface.tabActions = AgentChatTabActions(fork: {}, editAndResend: { _, _ in false }, switchAgent: { start, request, prompt, _ in
            sent.requests.append(request)
            sent.starts.append(start)
            sent.prompts.append(prompt)
            return sent.takes
        })
        return (store, surface)
    }

    private func model(_ store: AgentChatStore, _ surface: AgentChatSurface) -> ChatPickerModel {
        ChatPickerModel(store, agentSwitch: surface.agentSwitch(store), ownRow: false, markScale: 1, dark: false)
    }

    private func checked(_ menu: UIMenu) -> [String] {
        menu.children.flatMap { element -> [String] in
            if let menu = element as? UIMenu { return checked(menu) }
            return (element as? UIAction).map { $0.state == .on ? [$0.title] : [] } ?? []
        }
    }

    private func settle(_ surface: AgentChatSurface) async {
        for _ in 0 ..< 1000 where surface.switchingAgent { await Task.yield() }
    }

    @Test func aPickShowsAndRunsNothingUntilSend() throws {
        let sent = Sent()
        let (store, surface) = chat(sent)
        #expect(model(store, surface).shownModelName == "Opus")
        try #require(surface.agentSwitch(store)).pick("codex", "gpt-6-luna")
        let shown = model(store, surface)
        #expect(shown.shownModelName == "GPT-6 Luna")
        #expect(shown.effort?.current == "medium" && shown.effort?.levels.count == 3)
        let menu = ChatPickerMenu(store: store, model: shown, actions: ChatPickerMenuActions()).modelUIMenu()
        // The first row and Codex's own row for it; none of Claude's models.
        #expect(checked(menu) == ["GPT-6 Luna", "GPT-6 Luna"])
        #expect(sent.starts.isEmpty)
    }

    @Test func theChatsOwnModelDropsThePick() throws {
        let (store, surface) = chat(Sent())
        try #require(surface.agentSwitch(store)).pick("codex", "gpt-6-luna")
        try #require(surface.agentSwitch(store)).drop()
        #expect(model(store, surface).shownModelName == "Opus")
        #expect(surface.agentSwitch(store)?.held == nil)
    }

    @Test func sendTakesThePickAndTheDraft() async throws {
        let sent = Sent()
        let (store, surface) = chat(sent)
        try #require(surface.agentSwitch(store)).pick("codex", "gpt-6-luna")
        try #require(surface.agentSwitch(store)).setEffort("high")
        surface.text = "Go on"
        try #require(surface.agentSwitch(store)).send([])
        // A second tap while it is on its way sends nothing more.
        #expect(surface.switchingAgent)
        try #require(surface.agentSwitch(store)).send([])
        await settle(surface)
        #expect(sent.starts == [AgentChatStart(harness: "codex", model: "gpt-6-luna", effort: "high")])
        #expect(sent.prompts == ["Go on"])
        #expect(surface.text.isEmpty && surface.agentSwitch(store)?.held == nil)
    }

    @Test func aRefusedSwitchKeepsTheDraftAndThePick() async throws {
        let sent = Sent()
        sent.takes = false
        let (store, surface) = chat(sent)
        try #require(surface.agentSwitch(store)).pick("codex", "gpt-6-luna")
        surface.text = "Go on"
        try #require(surface.agentSwitch(store)).send([])
        await settle(surface)
        #expect(surface.text == "Go on" && surface.switchingAgent == false)
        #expect(surface.agentSwitch(store)?.held?.model == "gpt-6-luna")
        // Sent again it is the same request, so the Mac answers the fork it may have made; a new pick is a new one.
        try #require(surface.agentSwitch(store)).send([])
        await settle(surface)
        try #require(surface.agentSwitch(store)).pick("codex", "gpt-6-luna")
        try #require(surface.agentSwitch(store)).send([])
        await settle(surface)
        #expect(sent.requests.count == 3 && sent.requests[0] == sent.requests[1] && sent.requests[1] != sent.requests[2])
        // The chat went on since: the fork that request may have made lacks that turn.
        store.apply(.batch(SmoothChatTests.turn(1)))
        try #require(surface.agentSwitch(store)).send([])
        await settle(surface)
        #expect(sent.requests.count == 4 && sent.requests[3] != sent.requests[2])
    }
}
#endif

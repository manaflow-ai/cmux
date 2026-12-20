@testable import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// The chat composer's folder chip before the first message (Aziz, 2026-12-15: "the folder picker
/// which only exists if the session isnt launched"): an agent tab the phone starts shows the
/// folder its first message starts in, a pick changes it, the start sends that folder, and once
/// the chat started the chip is gone and a late pick changes nothing.
@MainActor
@Suite struct ChatFolderChipStartTests {
    @MainActor
    final class Sink: AgentSessionSource {
        let summary = AgentSessionSummary(id: "t1", name: "Chat", harness: "claude", agentName: "Claude",
                                          cwd: "/Users/me/app", workspaceTitle: "app", macName: "MacBook Pro")
        var sent: [AgentClientIntent] = []
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
        func send(_ intent: AgentClientIntent) { sent.append(intent) }
    }

    @MainActor
    final class Mac {
        let sink = Sink()
        /// The folder each start asked for (what the coordinator reads from the source).
        var startedIn: [String?] = []
        weak var source: StartOnSendAgentSource?

        func source(choosesFolder: Bool) -> StartOnSendAgentSource {
            var hooks = StartOnSendAgentSource.Hooks(
                startWith: { [self] _, _ in
                    startedIn.append(source?.chosenFolder)
                    return .bound(session: "sess-1")
                },
                sessionSource: { [self] _ in sink },
                waitForMac: { true })
            hooks.choosesFolder = choosesFolder
            let made = StartOnSendAgentSource(summary: sink.summary, macName: "MacBook Pro", supported: true, hooks: hooks)
            source = made
            return made
        }
    }

    @Test func aNewChatShowsItsFolderAndAPickIsWhereItStarts() async throws {
        let mac = Mac()
        let source = mac.source(choosesFolder: true)
        let store = AgentChatStore(source: source)
        try await waitUntil("the folder chip shows the tab's folder") { store.newChatFolder == "/Users/me/app" }
        #expect(store.choosesFolder)
        store.chooseFolder("/Users/me/web")
        try await waitUntil("the chip follows the pick") { store.newChatFolder == "/Users/me/web" }
        #expect(source.chosenFolder == "/Users/me/web")
        source.send(.prompt(text: "Fix it", attachments: [], steer: false, promptID: "p1", resend: false))
        try await waitUntil("the chat starts") { source.phase == .bound(session: "sess-1") }
        #expect(mac.startedIn == ["/Users/me/web"])
        // Started: no chip, and a late pick is ignored (the chat's folder is the one it started in).
        try await waitUntil("the chat has its turn") { store.hasTurns }
        #expect(!store.choosesFolder)
        source.send(.setFolder("/Users/me/other"))
        #expect(source.chosenFolder == "/Users/me/web")
    }

    @Test func aSourceThatCannotChooseShowsNoChip() async throws {
        let mac = Mac()
        let source = mac.source(choosesFolder: false)
        let store = AgentChatStore(source: source)
        source.send(.setFolder("/Users/me/web"))
        try await Task.sleep(for: .milliseconds(50)) // test: nothing should happen; a slow run only makes the check weaker, never a failure
        #expect(store.newChatFolder == nil)
        #expect(!store.choosesFolder)
        #expect(source.chosenFolder == nil)
    }

    @Test func aChosenFolderWinsOverTheTabsOwnAndHomeRelativeResolves() {
        let known: Set<String> = ["/Users/me/app", "/Users/me/web"]
        #expect(LiveWorkspaceCreationBackend.macFolder("~/web", known: known) == "/Users/me/web")
        #expect(LiveWorkspaceCreationBackend.macFolder("/opt/site", known: known) == "/opt/site")
        #expect(LiveWorkspaceCreationBackend.macFolder(nil, known: known) == nil)
    }
}

import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextActions
@testable import CmuxNextDaemon
import CmuxNextServer
import CmuxNextTabs
import Foundation
import Testing

/// What a tab of another of the person's Macs says while it waits there, and its button (``AgentTabContent``).
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenedMacWaitsTests {
    typealias World = OpenedMacShowTests.World

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// The saved screen needs `attach-no-start-v1` there; without it the page says so. Restart is the one start.
    @Test(arguments: [[], ["attach-no-start-v1"]]) func aParkedTerminalShowsWhyItWaitsAndRestarts(capabilities: [String]) async throws {
        let world = try await World(opened: true, capabilities: capabilities); defer { world.close() }
        let tab = try world.fill(OpenedMacShowTests.parkedShell)
        let page = try #require(AgentTabContent.parked(tab, of: world.machine, in: world.services) as? MachineWaitsView)
        #expect(AgentTabContent.parked(tab, of: world.machine, in: world.services) === page)
        if capabilities.isEmpty {
            #expect(page.text.contains(JoinedMachine.savedScreenNeedsUpdate))
            #expect(world.wire.count("attach-surface") == 0)
        } else {
            try await World.until { page.text.contains("$ make\ndone") }
            #expect(page.text.contains("$ make\ndone") && !page.text.contains(JoinedMachine.savedScreenNeedsUpdate))
        }
        #expect(world.wire.count("restart-tab") == 0)

        var restarted: [ActionTargetRef?] = []
        world.services.registry.bind(TabRestart.action, invoke: { restarted.append($0.target) })
        #expect(page.buttonTitle == JoinedMachine.restartTerminal)
        page.press()
        #expect(restarted == [ActionTargetRef(kind: .tab, id: tab.id)])

        // The shell runs again: the page goes, and the terminal is back.
        let running = try world.fill(TabSnapshot(surface: 1, tabResourceID: "tab_shell", terminalResourceID: "term_shell", title: "shell"))
        #expect(AgentTabContent.parked(running, of: world.machine, in: world.services) == nil)
        #expect(world.services.agentTabs.notices.isEmpty)
    }

    /// Show Chat opens the chat on the next connection only; a later one is judged again.
    @Test func showChatOpensASleepingChatOnce() async throws {
        let world = try await World(opened: true); defer { world.close() }
        let key = AgentTabKey(machine: world.machine.machineID, key: "tab_chat"), tabs = world.services.agentTabs
        let directory = FileManager.default.temporaryDirectory.appending(path: "opened-mac-waits-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "index.html")
        try Data("<html><body></body></html>".utf8).write(to: file)
        tabs.views[key] = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), allowsTabConversion: true), source: .bundled(file)))
        // This world has no window: the chat's own gate, for a tab that is on screen.
        _ = try world.fill(OpenedMacShowTests.chat())
        let gate = try #require(AgentTabContent.showGate(for: key, of: key.machine, in: world.services)), store = world.machine.store
        tabs.showGates[key] = AgentSessionShowOnly(tab: { .init(key.key, in: store) }, isShown: { true }, report: { gate.report($0) })
        _ = try await world.showChat()
        let page = try #require(tabs.notices[key] as? MachineWaitsView)
        #expect(tabs.views[key] != nil && tabs.view(for: key.key, machine: key.machine) == nil, "the page stays, under the button")
        #expect(page.text.contains(JoinedMachine.chatAsleep) && page.buttonTitle == JoinedMachine.showChat)
        #expect(world.wire.count("agent-session-attach") == 0)

        page.press()
        #expect(tabs.notices[key] == nil)
        _ = try await world.showChat()
        #expect(world.wire.count("agent-session-attach") == 1)
        _ = try await world.showChat()
        #expect(world.wire.count("agent-session-attach") == 1)
    }

    /// The person started this chat here: its first connection opens it, whatever its agent does. The next one is judged.
    @Test func aChatStartedFromHereOpensOnItsFirstConnection() async throws {
        let world = try await World(opened: true, capabilities: ["agent-session-start-v1"]); defer { world.close() }
        var new = OpenedMacShowTests.chat()
        new.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "registry:11111111-2222-3333-4444-555555555555", hostName: "Studio", session: nil, harness: "claude"))
        let tab = try world.fill(new), key = AgentTabKey(machine: world.machine.machineID, key: tab.id), store = world.machine.store
        // This world has no window: a gate for a tab that is on screen.
        world.services.agentTabs.showGates[key] = AgentSessionShowOnly(tab: { .init(key.key, in: store) }, isShown: { true }, report: { _ in })
        let host = try #require(world.services.agentTabs.remoteHostScoped(key)), chat = OpenedMacShowTests.session
        let page = try #require(try await host.handshake(sessionId: nil).connection?.remote)
        let first = try await world.ask(page, [("session/new", #"{"cwd":"/Users/sam/fun/project","_meta":{"acpmux":{"harness":"claude"}}}"#),
                                               ("_acpmux/attach", #"{"sessionId":"\#(chat)"}"#)])
        #expect(world.wire.count("agent-session-start") == 1 && world.wire.attached == [chat], "the new chat did not open: \(first)")
        let next = try #require(try await host.handshake(sessionId: chat).connection?.remote)
        #expect(try await world.connect(next, session: chat).contains(#""error""#))
        #expect(world.wire.attached == [chat], "the next connection was not judged")
    }

    /// A cmux there that can show a chat without an open needs no click.
    @Test func aNewerCmuxThereShowsASleepingChat() async throws {
        let world = try await World(opened: true, capabilities: ["agent-session-visible-v1"]); defer { world.close() }
        let answer = try await world.showChat()
        #expect(!answer.contains(#""error""#))
        #expect(world.wire.count("agent-session-attach") == 1 && world.wire.count("mobile-chat-sessions") == 0)
    }
}

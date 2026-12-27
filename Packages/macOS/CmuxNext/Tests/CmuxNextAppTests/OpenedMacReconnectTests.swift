import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextHome
import CmuxNextPages
import CmuxNextResources
import CmuxNextServer
import CmuxNextTabs
import Foundation
import MessagesLabHome
import CmuxNextCompat
import Testing

/// What this app asks another of the person's Macs right after the link came back, and for a card, a list or a search:
/// none of it starts a shell or an agent there (``OpenedMacShowTests``).
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenedMacReconnectTests {
    typealias World = OpenedMacShowTests.World
    nonisolated static let linkedTab = "tab_0123456789abcdef0123456789abcdef"

    private static func shell(parked: Bool, id: String = "tab_shell") -> TabSnapshot {
        var tab = OpenedMacShowTests.parkedShell
        tab.tabResourceID = ResourceID(rawValue: id)
        if !parked { (tab.dead, tab.relaunch) = (false, nil) }
        return tab
    }

    /// The link of the terminal's view ends, and the view knows it.
    private static func drop(_ entry: TerminalEntry, in world: World) async throws {
        world.wire.dropViews()
        let isDown = { if case .disconnected = entry.io.attachPhase { true } else { false } }
        try await World.until(isDown)
        try #require(isDown(), "the view did not see its link end: \(entry.io.attachPhase)")
    }

    /// A terminal ran, the link dropped, and that Mac's cmux came back with the tab parked. Until the new tree is here the
    /// store still shows a running terminal, and an attach would start the shell. Any other machine attaches at once.
    @Test(arguments: [true, false]) func aTabParkedWhileTheLinkWasDownIsNotStartedAtTheReconnect(opened: Bool) async throws {
        let world = try await World(opened: opened); defer { world.close() }
        let entry = world.services.cache.terminal(for: try world.fill(Self.shell(parked: false)), daemon: world.machine)
        try await World.until { world.wire.count("attach-surface") == 1 }
        try #require(world.wire.count("attach-surface") == 1)
        try await Self.drop(entry, in: world)

        try world.reconnect()
        entry.io.reconnect() // a key or focus asks for it too
        try await Task.sleep(for: .milliseconds(1200))
        #expect((world.wire.count("attach-surface") == 1) == opened, "attached under the tree from before the reconnect, now \(entry.io.attachPhase)")

        _ = try world.fill(Self.shell(parked: true))
        try await Task.sleep(for: .milliseconds(600))
        #expect((world.wire.count("attach-surface") == 1) == opened)
    }

    /// The new tree shows the terminal running: the view attaches with no click. A tree without the terminal proves nothing.
    @Test func aRunningTerminalAttachesAgainWhenTheNewTreeIsHere() async throws {
        let world = try await World(opened: true); defer { world.close() }
        let entry = world.services.cache.terminal(for: try world.fill(Self.shell(parked: false)), daemon: world.machine)
        try await World.until { world.wire.count("attach-surface") == 1 }
        try await Self.drop(entry, in: world)
        try world.reconnect()
        try await Task.sleep(for: .milliseconds(300))
        let early = world.wire.count("attach-surface")
        _ = try world.fill(Self.shell(parked: false))
        try await World.until { world.wire.count("attach-surface") > early }
        #expect(early == 1 && world.wire.count("attach-surface") == 2, "now \(entry.io.attachPhase), tab here \(world.machine.store.tab(id: "tab_shell") != nil), cached \(world.services.cache.existingTerminal("tab_shell") === entry)")
    }

    /// A chip's hover card: `read-screen` starts a parked tab, on this Mac too. A cmux that can say the saved screen is asked for it.
    @Test(arguments: [true, false], [true, false]) func theHoverCardOfAParkedTabStartsNothing(opened: Bool, saysScreen: Bool) async throws {
        let world = try await World(opened: opened, capabilities: saysScreen ? ["attach-no-start-v1"] : []); defer { world.close() }
        _ = try world.fill(Self.shell(parked: true, id: Self.linkedTab))
        let provider = HomeLinkPreviewProvider(services: world.services)
        let url = try #require(URL(string: "\(world.services.linkScheme)://tab/\(Self.linkedTab)"))
        let card = await provider.details(for: url, preview: provider.preview(for: url, kind: .terminal))
        #expect(card.title == "shell")
        #expect(world.wire.count("read-screen") == 0)
        #expect(card.lines == (saysScreen ? ["$ make", "done"] : []))
        #expect(world.wire.count("attach-surface") == (saysScreen ? 1 : 0))
    }

    /// The Task Manager and the hover card's numbers: `terminal-resources` starts each parked tab it names.
    @Test(arguments: [true, false]) func theNumbersOfAParkedTabStartNothing(opened: Bool) async throws {
        let world = try await World(opened: opened, capabilities: ["terminal-resources-v1"]); defer { world.close() }
        _ = try world.fill(Self.shell(parked: true))
        _ = await world.services.resources.sample(.workspace(try #require(world.machine.store.workspaces.first).id))
        #expect(world.wire.count("terminal-resources") == 0)
    }

    /// Search and the question before a close read terminals by the numbers of the tree: not of the tree from before.
    @Test func aSearchOrACloseReadsNothingUnderTheOldTree() async throws {
        let world = try await World(opened: true); defer { world.close() }
        let tab = try world.fill(Self.shell(parked: false)), workspace = try #require(world.machine.store.workspaces.first)
        try world.reconnect()
        let found = GlobalSearchHandlers.searchable([(workspace, world.machine)], titles: TabTitleResolver(services: world.services))
        #expect(found.count == 1 && found.first?.source.terminal == nil)
        _ = await world.machine.processAnswers(of: [tab])
        #expect(world.wire.count("process-info") == 0)
    }

    /// A chat attaches by its tab's number, and after a restart there that number can be another chat's.
    @Test func aChatDoesNotAttachUnderTheOldTree() async throws {
        let world = try await World(opened: true); defer { world.close() }
        world.wire.status = "ready"
        let tab = try world.fill(OpenedMacShowTests.chat())
        try world.reconnect()
        await #expect(throws: (any Error).self) { _ = try await world.showChat(tab) }
        #expect(world.wire.count("agent-session-attach") == 0)
    }

    /// Its cmux restarted there and gave its numbers anew: the number that the page knows is now another chat's.
    @Test(arguments: ["registry:11111111-2222-3333-4444-555555555555", "install:5e0f"]) func aChatAttachesByItsNumberInTheNewTree(host: String) async throws {
        let world = try await World(opened: true); defer { world.close() }
        world.wire.status = "ready"
        let tab = try #require(world.fill([OpenedMacShowTests.chat(0, host: host, number: 1), OpenedMacShowTests.chat(1, host: host, number: 2)]).first)
        let chat = OpenedMacShowTests.session, page = try await world.route(of: tab)
        world.wire.numbers = [1: OpenedMacShowTests.sessions[1], 2: chat]
        try world.reconnect(restarted: "boot-2")
        _ = try? await world.connect(page, session: chat)
        #expect(world.wire.attached.isEmpty, "attached under the tree from before the restart")
        let now = try #require(world.fill([OpenedMacShowTests.chat(0, host: host, number: 2), OpenedMacShowTests.chat(1, host: host, number: 1)], generation: "boot-2").first)
        _ = try await world.connect(page, session: chat)
        _ = try await world.showChat(now)
        #expect(world.wire.attached == [chat, chat])
    }

    @Test func aChatThatTheNewTreeDoesNotHaveIsRefused() async throws {
        let world = try await World(opened: true); defer { world.close() }
        world.wire.status = "ready"
        let page = try await world.route(of: try world.fill(OpenedMacShowTests.chat(0, host: "install:5e0f", number: 1)))
        try world.reconnect(restarted: "boot-2")
        world.fill([OpenedMacShowTests.chat(1, host: "install:5e0f", number: 1)], generation: "boot-2")
        _ = try? await world.connect(page, session: OpenedMacShowTests.session)
        #expect(world.wire.attached.isEmpty)
    }

    /// The page's connection is its own: it can reach the new run of that cmux before this app has the new tree.
    @Test func nothingAttachesToARunThatTheTreeIsNotOf() async throws {
        let world = try await World(opened: true); defer { world.close() }
        world.wire.status = "ready"
        let tab = try world.fill(OpenedMacShowTests.chat())
        world.wire.generation = "boot-2"
        _ = try? await world.showChat(tab)
        #expect(world.wire.attached.isEmpty)
    }

    /// A folder trust answer goes to the tab's number too, on a connection of its own: never to the tab that has it in a new run.
    @Test func aTrustAnswerReachesNoOtherTab() async throws {
        let world = try await World(opened: true, capabilities: ["agent-session-trust-v1"]); defer { world.close() }
        let tab = try #require(world.fill([OpenedMacShowTests.chat(0), OpenedMacShowTests.chat(1)]).first)
        let page = try await world.route(of: tab), trust = ("acp.trust.set", #"{"cwd":"/Users/sam/fun/project","level":"trusted"}"#)
        world.wire.generation = "boot-2"
        world.wire.numbers = [1: OpenedMacShowTests.sessions[1], 2: OpenedMacShowTests.session]
        #expect(try await world.ask(page, [trust]).contains(#""error""#))
        #expect(world.wire.trusted.isEmpty, "the answer went by a number of the run before")
        try world.reconnect(restarted: "boot-2")
        let host = "registry:11111111-2222-3333-4444-555555555555"
        world.fill([OpenedMacShowTests.chat(0, host: host, number: 2), OpenedMacShowTests.chat(1, host: host, number: 1)], generation: "boot-2")
        _ = try await world.ask(page, [trust])
        #expect(world.wire.trusted == [OpenedMacShowTests.session])
    }

    /// The same for a terminal: an older cmux starts the shell, one with `attach-no-start-v1` does not.
    @Test(arguments: [true, false]) func aTerminalIsNotAttachedToARunThatTheTreeIsNotOf(older: Bool) async throws {
        let world = try await World(opened: true, capabilities: older ? [] : ["attach-no-start-v1"]); defer { world.close() }
        world.wire.generation = "boot-2"
        let entry = world.services.cache.terminal(for: try world.fill(Self.shell(parked: false)), daemon: world.machine)
        if !older { try await World.until { world.wire.count("attach-surface") > 0 } }
        try await Task.sleep(for: .milliseconds(1200))
        #expect((world.wire.count("attach-surface") == 0) == older, "now \(entry.io.attachPhase)")
    }

    /// Three chats of one Mac come back together: its state is read once, not once for each.
    @Test func theChatsOfAMacShareOneReadOfItsState() async throws {
        let world = try await World(opened: true); defer { world.close() }
        world.wire.status = "waiting"
        let tabs = world.fill((0..<3).map(OpenedMacShowTests.chat))
        async let first = world.showChat(tabs[0])
        async let second = world.showChat(tabs[1])
        async let third = world.showChat(tabs[2])
        _ = try await (first, second, third)
        #expect(world.wire.count("agent-session-attach") == 3)
        #expect(world.wire.count("mobile-chat-sessions") == 6, "one list for each of the three states, and one for each chat right before its attach")
        #expect(world.wire.count("chat.list") == 1 && world.wire.count("git.status") == 1)
    }

    /// Text typed while the link was down is only in the page. The page stays under the button and comes back with it.
    @Test func thePageOfAChatThatWaitsAgainKeepsWhatWasTyped() async throws {
        let world = try await World(opened: true); defer { world.close() }
        let tabs = world.services.agentTabs, tab = try world.fill(OpenedMacShowTests.chat())
        try #require(tabs.canHostChat, "this build has no agent page")
        let key = AgentTabKey(machine: world.machine.machineID, key: tab.id)
        let page = try #require(tabs.view(for: tab.id, machine: key.machine))
        let gate = try #require(AgentTabContent.showGate(for: key, of: key.machine, in: world.services))
        gate.report(.asleep)
        #expect(tabs.views[key] === page, "the page went with the text")
        #expect(tabs.view(for: tab.id, machine: key.machine) == nil, "the page shows over the button")
        let pushed = AsyncStream.makeStream(of: Bool.self)
        let events = try #require(page.pageEvents, "the page has no events")
        let hears = try await events.subscribe(AgentPageProvider.hostEvents, filter: .null, context: PageCallContext(page: PageDescriptor.agent.id)) { pushed.continuation.yield($0 == AgentPageEvent.command("askAgain").data) }
        defer { hears.cancel() }
        try #require(tabs.notices[key] as? MachineWaitsView).press()
        #expect(tabs.notices[key] == nil && tabs.view(for: tab.id, machine: key.machine) === page)
        // The page asks again now, not when its own wait ends (up to 30 s).
        Task { try? await Task.sleep(for: .seconds(10)); pushed.continuation.finish() } // task-owner: the test; it ends the stream below
        var asked = false
        for await isAsk in pushed.stream where isAsk { asked = true; break }
        #expect(asked, "the click did not reach the page")
    }
}

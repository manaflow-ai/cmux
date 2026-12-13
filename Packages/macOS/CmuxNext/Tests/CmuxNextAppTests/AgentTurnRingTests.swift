import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
import Testing

/// An agent chat in the GUI rings its pane when its turn ends, as a terminal agent's notification
/// does (Austin, 2026-10-20: "blue attention ring panes also over the GUI if they are finished").
/// acpmux reads a turn that ends in a shown chat at once (cx-n8ou), so no notification marks it;
/// the app keeps the ring until the person goes into the pane. Leo (2026-10-21): "the model
/// response does a double blue ring pulse", agreed not to be the default, so the ring is opt-in
/// (`notifications.attention.agentChats`) and themed like every attention ring.
@MainActor @Suite(.serialized)
struct AgentTurnRingTests {
    @Test func aTurnThatStopsWorkingReportsItsEnd() {
        let turns = AgentTurnStateStore()
        var ended: [String] = []
        turns.onTurnEnded = { ended.append($0) }
        turns.apply(session: "s1", state: .working, lastMessage: nil, muted: false, title: nil, detail: nil)
        turns.apply(session: "s1", state: nil, lastMessage: nil, muted: false, title: nil, detail: nil)
        #expect(ended == ["s1"])
        // The watch closing is not an end.
        turns.apply(session: "s2", state: .working, lastMessage: nil, muted: false, title: nil, detail: nil)
        turns.clearLive()
        #expect(ended == ["s1"], "the watch closing rang a chat")
    }

    /// Leo (2026-10-21): no blinky on turn end for the GUI by default. An agent chat's pane rings
    /// only with `notifications.attention.agentChats` on; off, a finished turn leaves no mark, and
    /// turning it off clears a ring already showing.
    @Test func aFinishedTurnRingsNothingByDefault() throws {
        _ = NSApplication.shared
        #expect(AttentionSettings().agentChatRing == .none, "agent chat panes ring by default")
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:ring", session: "s1", harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat])])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let workspace = try #require(store.workspaces.first)
        let design = DesignSettings.shared
        let before = design.attention
        defer { design.attention = before }
        design.attention = AttentionSettings()
        let service = NotificationCenterService()
        service.agentTurnEnded(session: "s1", in: store)
        #expect(service.agentFinished.isEmpty, "a finished turn was recorded for a ring by default")
        #expect(service.attentionMarks(for: workspace).isEmpty, "a finished reply rang its pane by default")
        design.attention.agentChatRing = .ring
        service.agentTurnEnded(session: "s1", in: store)
        #expect(service.attentionMarks(for: workspace).count == 1, "the opt-in ring did not ring")
        design.attention.agentChatRing = .none
        #expect(service.attentionMarks(for: workspace).isEmpty, "turning agent chat rings off left the ring")
    }

    /// https://github.com/manaflow-ai/cmux/issues/34447: a finished agent's chat whose turn
    /// notification is unread shows the blue dot, so its pane rings too, whatever
    /// `notifications.attention.agentChats` says; with that off the ring takes the terminal look.
    /// Reading the tab clears the ring with the dot.
    @Test func anUnreadAgentChatRingsLikeItsDotWithTheDefaultSettings() throws {
        _ = NSApplication.shared
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:unread", session: "s1", harness: "claude"))
        chat.notification = TabNotification(notification: NotificationID(rawValue: 9), unread: true, level: .info, source: "agent")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat])])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let workspace = try #require(store.workspaces.first)
        let tab = try #require(workspace.screens.first?.panes.first?.tabs.first)
        let design = DesignSettings.shared
        let before = design.attention
        defer { design.attention = before }
        design.attention = AttentionSettings()
        #expect(tab.showsUnread, "the fixture's chat has no unread dot")
        let service = NotificationCenterService()
        let mark = try #require(service.attentionMarks(for: workspace).values.first, "an unread agent chat shows its dot but its pane has no ring")
        #expect(mark.agentChat == false, "with agent chat rings off, an unread chat must draw the terminal look, which draws")
        #expect(service.hasHighlight(workspace))
        design.attention.agentChatRing = .ring
        #expect(service.attentionMarks(for: workspace).values.first?.agentChat == true, "on, the chat's own look draws")
        design.attention.terminalRing = .none
        design.attention.agentChatRing = .none
        #expect(service.attentionMarks(for: workspace).isEmpty, "every ring look off still rang")
        design.attention = AttentionSettings()
        service.acknowledge(tab)
        #expect(service.attentionMarks(for: workspace).isEmpty, "reading the chat left its ring")
    }

    /// Leo (2026-11-06): "why would it be doing anything inside a chat if the chat itself is
    /// thinking?" A chat whose turn runs draws no attention ring: not its unread notification, not
    /// the opt-in turn-end ring, not an agent's earlier mark. When the turn stops, the ring is back.
    @Test func aThinkingChatDrawsNoRing() throws {
        _ = NSApplication.shared
        let host = "install:thinking", turns = AgentTurnStateStore.shared
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: "thinking-s1", harness: "claude"))
        chat.notification = TabNotification(notification: NotificationID(rawValue: 9), unread: true, level: .info, source: "agent")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat])])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let workspace = try #require(store.workspaces.first)
        let tab = try #require(workspace.screens.first?.panes.first?.tabs.first)
        let design = DesignSettings.shared
        let before = design.attention
        turns.mirroredHosts.insert(host)
        defer {
            design.attention = before
            turns.setState(nil, session: "thinking-s1")
            turns.mirroredHosts.remove(host)
        }
        design.attention = AttentionSettings()
        design.attention.agentChatRing = .ring
        let service = NotificationCenterService()
        service.agentFinished[tab.id] = 1 << 62
        #expect(service.attentionMarks(for: workspace).count == 1, "the fixture's chat has no ring to stop")
        turns.setState(.working, session: "thinking-s1")
        #expect(service.attentionMarks(for: workspace).isEmpty, "a chat that is thinking drew a ring")
        service.agentFinished[tab.id] = nil
        #expect(service.attentionMarks(for: workspace).isEmpty, "a thinking chat's unread notification drew a ring")
        turns.setState(.needsInput, session: "thinking-s1")
        #expect(service.attentionMarks(for: workspace).count == 1, "a chat waiting on the person lost its ring")
        turns.setState(nil, session: "thinking-s1")
        #expect(service.attentionMarks(for: workspace).count == 1, "the ring did not come back when the turn stopped")
    }

    /// https://github.com/manaflow-ai/cmux/issues/74457: acpmux says `working` for a chat whose turn ended while a
    /// background command it started still runs, and the daemon posts its "finished" all the same. That chat is
    /// finished and unread, not thinking: its pane rings with the default settings, as its dot shows. A turn that
    /// runs (a start time) still rings nothing, background command or not.
    @Test func aFinishedChatWithABackgroundCommandStillRings() throws {
        _ = NSApplication.shared
        let host = "install:background", session = "background-s1", turns = AgentTurnStateStore.shared
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: session, harness: "claude"))
        chat.notification = TabNotification(notification: NotificationID(rawValue: 9), unread: true, level: .info, source: "agent")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat])])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let workspace = try #require(store.workspaces.first)
        let design = DesignSettings.shared
        let before = design.attention
        turns.mirroredHosts.insert(host)
        defer {
            design.attention = before
            turns.apply(session: session, state: nil, lastMessage: nil, muted: false, title: nil, detail: nil, recordsTimeline: false)
            turns.mirroredHosts.remove(host)
        }
        design.attention = AttentionSettings()
        let service = NotificationCenterService()
        let background = AgentChatDetail(commandsRunning: 1)
        turns.apply(session: session, state: .working, lastMessage: nil, muted: false, title: nil, detail: background, recordsTimeline: false)
        #expect(service.attentionMarks(for: workspace).count == 1,
                "a finished chat whose background command still runs drew no ring (acpmux reads it as working)")
        var running = background
        running.turnStartedAtMs = 1
        turns.apply(session: session, state: .working, lastMessage: nil, muted: false, title: nil, detail: running, recordsTimeline: false)
        #expect(service.attentionMarks(for: workspace).isEmpty, "a chat whose turn runs drew a ring")
        turns.apply(session: session, state: .working, lastMessage: nil, muted: false, title: nil, detail: nil, recordsTimeline: false)
        #expect(service.attentionMarks(for: workspace).isEmpty, "a working chat with no detail drew a ring")
        #expect(!AgentTurnState.thinks(.working, detail: AgentChatDetail(subagentsRunning: 2)), "only subagents running is no turn")
        #expect(!AgentTurnState.thinks(nil, detail: nil) && !AgentTurnState.thinks(.needsInput, detail: nil))
    }

    /// One agent chat whose turn ended, with the opt-in agent chat ring on (the turn-end ring
    /// exists only then); `restore` puts the attention settings back.
    private static func chatTab() throws -> (NotificationCenterService, WorkspaceModel, TabModel, restore: @MainActor () -> Void) {
        _ = NSApplication.shared
        let design = DesignSettings.shared
        let before = design.attention
        design.attention.agentChatRing = .ring
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:finished", session: "s1", harness: "claude"))
        let store = DaemonStore()
        let pane = PaneSnapshot(id: 1, tabs: [chat])
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let workspace = try #require(store.workspaces.first)
        let tab = try #require(workspace.screens.first?.panes.first?.tabs.first)
        let service = NotificationCenterService()
        service.agentFinished[tab.id] = 1 << 62
        return (service, workspace, tab, { design.attention = before })
    }

    @Test func aFinishedChatRingsItsPane() throws {
        let (service, workspace, _, restore) = try Self.chatTab()
        defer { restore() }
        #expect(service.attentionMarks(for: workspace).count == 1, "the finished chat's pane has no ring")
    }

    /// The default `focus` (https://github.com/manaflow-ai/cmux/issues/25662): selecting the pane
    /// reads its finished turn, and the ring does not come back.
    @Test func focusClearsTheRingWithTheDefaultSettings() throws {
        let (service, workspace, tab, restore) = try Self.chatTab()
        defer { restore() }
        service.interacted(.focus, tab: tab)
        #expect(service.attentionMarks(for: workspace).isEmpty, "selecting the pane left the ring")
        service.interacted(.focus, tab: tab)
        #expect(service.attentionMarks(for: workspace).isEmpty, "the ring came back")
    }

    @Test func underTheClickModeFocusKeepsTheRingAndAClickBlinksItOut() throws {
        let (service, workspace, tab, restore) = try Self.chatTab()
        defer { restore() }
        service.preferences.dismissal = .click
        service.interacted(.focus, tab: tab)
        #expect(service.attentionMarks(for: workspace).count == 1, "focus cleared the ring")
        service.interacted(.click, tab: tab)
        #expect(service.attentionMarks(for: workspace).isEmpty, "the click left the ring")
        #expect(service.entryReads.contains(tab.id), "the click's read would not blink the ring out")
    }

    @Test func markReadClearsTheRingWithoutTheFlash() throws {
        let (service, workspace, tab, restore) = try Self.chatTab()
        defer { restore() }
        service.acknowledge(tab)
        #expect(service.attentionMarks(for: workspace).isEmpty)
        #expect(!service.entryReads.contains(tab.id))
    }
}

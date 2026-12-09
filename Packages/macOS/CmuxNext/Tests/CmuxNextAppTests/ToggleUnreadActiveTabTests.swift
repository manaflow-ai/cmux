import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextRemote
import CmuxNextSettings
import CmuxNextWakeups
import Foundation
import Testing

/// Option-Command-U (`toggleUnread`) toggles unread on the active (or targeted) tab only.
/// Covers split-pane toggling, per-tab rings, palette parity, workspace manual marks, transient
/// focus loss (app switch / palette / sidebar), dismissal policies, remote/forked-machine isolation,
/// and opt-in agent turn-end rings.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct ToggleUnreadActiveTabTests {
    private static let capabilities = #"["state-resources-v1","tab-mark-unread-v1","notification-ack-v1","tab-attention-v1","tab-attention-request-id-v1"]"#

    private static func press(_ services: AppServices, _ id: ActionID = "toggleUnread") {
        #expect(services.registry.perform(id, invocation: ActionInvocation(origin: .user)), "\(id) did not run")
    }

    // MARK: - Same-tree daemon integration tests

    private struct TwoTabs {
        var pane: PaneController
        var shown: TabModel
        var other: TabModel
        var workspace: WorkspaceModel
    }

    private static func twoTabs(_ services: AppServices, _ connection: DaemonConnection) async throws -> TwoTabs {
        try await PinnedPageTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
        let window = try #require(services.windows.active)
        let pane = try #require(window.focusedPane, "the window has no focused pane")
        let workspace = try #require(window.state.workspaceID.flatMap(services.workspace(id:)), "no workspace in the active window")
        let store = services.daemon.store
        let other = try #require(pane.pane.tabs.first, "the pane has no tab")
        let surface = try await connection.newTab(in: pane.pane.handle).surface
        try await PinnedPageTests.until({ store.tab(surface: surface) != nil }, report: { "the daemon never made the second tab" })
        let shown = try #require(store.tab(surface: surface))
        try await PinnedPageTests.until({ pane.orderedIDs.contains { $0.rawValue == shown.id } },
                                        report: { "the strip never showed \(shown.id): \(pane.orderedIDs.map(\.rawValue))" })
        pane.select(StripTabID(shown.id))
        try #require(pane.stripModel.selectedID?.rawValue == shown.id)
        #expect(!workspace.showsUnreadDot, "a fresh workspace has no unread dot")
        return TwoTabs(pane: pane, shown: shown, other: other, workspace: workspace)
    }

    private static func rings(_ services: AppServices, _ workspace: WorkspaceModel, showing tab: TabModel) -> Bool {
        !services.notifications.attentionMarks(for: workspace) { _ in tab.id }.isEmpty
    }

    /// Two splits in one workspace: focus left -> Cmd-Opt-U (left rings) -> focus right -> Cmd-Opt-U
    /// (both splits ring, left does NOT disappear) -> Cmd-Opt-U again on right (only right clears,
    /// left STILL rings) -> Cmd-Opt-U again on right (both ring again).
    @Test(.enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
    func twoSplitsMarkAndToggleIndependently() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            try await PinnedPageTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
            let window = try #require(services.windows.active)
            let left = try #require(window.focusedPane, "the window has no focused pane")
            let workspace = try #require(window.state.workspaceID.flatMap(services.workspace(id:)), "no workspace")
            let leftTab = try #require(left.pane.tabs.first, "left pane has no tab")
            let split = try await connection.split(left.pane.handle, direction: .right)
            try await PinnedPageTests.until({ window.content?.panes.count == 2 }, report: { "split never mounted two panes" })
            let right = try #require(window.content?.panes.values.first { $0.pane.id != left.pane.id }, "right pane missing")
            try await PinnedPageTests.until({ right.pane.tabs.contains { $0.surface == split.surface } }, report: { "right pane tab never arrived" })
            let rightTab = try #require(right.pane.tabs.first { $0.surface == split.surface }, "right pane has no tab")

            // Focus left split and press Cmd-Opt-U.
            window.content?.layoutModel.focus(left.layoutPaneID, source: .pointer)
            try await PinnedPageTests.until({ window.focusedPane?.pane.id == left.pane.id }, report: { "left pane did not focus" })
            Self.press(services)
            try await PinnedPageTests.until({ leftTab.markedUnread }, report: { "Cmd-Opt-U did not mark left split" })
            var marks = services.notifications.attentionMarks(for: workspace)
            #expect(marks[left.layoutPaneID] != nil, "left split has no ring")
            #expect(marks[right.layoutPaneID] == nil, "right split should not ring yet")

            // Focus right split and press Cmd-Opt-U: right rings AND left keeps its ring.
            window.content?.layoutModel.focus(right.layoutPaneID, source: .pointer)
            try await PinnedPageTests.until({ window.focusedPane?.pane.id == right.pane.id }, report: { "right pane did not focus" })
            Self.press(services)
            try await PinnedPageTests.until({ rightTab.markedUnread }, report: { "Cmd-Opt-U did not mark right split" })
            #expect(leftTab.markedUnread, "Cmd-Opt-U on right split cleared left split's unread mark")
            marks = services.notifications.attentionMarks(for: workspace)
            #expect(marks[left.layoutPaneID] != nil, "left split lost its ring when marking right split")
            #expect(marks[right.layoutPaneID] != nil, "right split did not show its ring")

            // Press Cmd-Opt-U again on right split: only right clears; left keeps its ring.
            Self.press(services)
            try await PinnedPageTests.until({ !rightTab.markedUnread }, report: { "second Cmd-Opt-U did not clear right split" })
            #expect(leftTab.markedUnread, "second Cmd-Opt-U on right split cleared left split too")
            marks = services.notifications.attentionMarks(for: workspace)
            #expect(marks[left.layoutPaneID] != nil, "left split lost its ring when toggling right split off")
            #expect(marks[right.layoutPaneID] == nil, "right split still rings after toggling off")

            // Press Cmd-Opt-U a third time on right split: real toggle back on.
            Self.press(services)
            try await PinnedPageTests.until({ rightTab.markedUnread }, report: { "third Cmd-Opt-U did not re-mark right split" })
            #expect(leftTab.markedUnread)
        }
    }

    @Test(.enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
    func twoTabsInOnePaneToggleIndependentlyAndRingFollowsShownTab() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let setup = try await Self.twoTabs(services, connection)
            try TabUnreadMark.set(true, tab: setup.other, daemon: services.daemon)
            try await PinnedPageTests.until({ setup.other.markedUnread }, report: { "other tab never marked" })
            #expect(setup.workspace.showsUnreadDot)

            Self.press(services)
            try await PinnedPageTests.until({ setup.shown.markedUnread },
                                            report: { "Cmd-Opt-U did not mark shown tab while other tab was unread" })
            #expect(setup.other.markedUnread, "Cmd-Opt-U cleared another tab in the same pane")
            #expect(!setup.workspace.markedUnread, "Cmd-Opt-U marked the workspace instead of the tab")
            #expect(Self.rings(services, setup.workspace, showing: setup.shown))

            Self.press(services)
            try await PinnedPageTests.until({ !setup.shown.markedUnread }, report: { "second press did not read shown tab" })
            #expect(setup.other.markedUnread, "second press cleared the hidden tab too")
            #expect(!Self.rings(services, setup.workspace, showing: setup.shown), "read tab still rings")
            #expect(Self.rings(services, setup.workspace, showing: setup.other), "pane should ring when showing unread tab")
            #expect(setup.workspace.showsUnreadDot, "workspace lost its dot while hidden tab is still unread")
        }
    }

    @Test(.enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
    func paletteMarkTabUnreadMatchesOptionCommandUAndIgnoresWorkspaceMark() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let setup = try await Self.twoTabs(services, connection)
            WorkspaceUnreadMark.set(true, on: [setup.workspace], daemon: services.daemon)
            try await PinnedPageTests.until({ setup.workspace.markedUnread }, report: { "workspace never marked unread" })

            Self.press(services, "palette.toggleTabUnread")
            try await PinnedPageTests.until({ setup.shown.markedUnread }, report: { "palette toggle did not mark active tab" })
            #expect(setup.workspace.markedUnread, "tab toggle should not clear the workspace's own mark")

            Self.press(services, "palette.toggleTabUnread")
            try await PinnedPageTests.until({ !setup.shown.markedUnread }, report: { "second palette toggle did not read active tab" })
            #expect(setup.workspace.markedUnread)
        }
    }

    // MARK: - In-memory edge-case boundary tests (fast, deterministic)

    private static func makeStoreWithTab(in store: DaemonStore, name: String, tabID: String = "tab_1",
                                         notification: TabNotification? = nil,
                                         conversation: ConversationTabRef? = nil,
                                         capabilities: String = Self.capabilities) throws -> (WorkspaceModel, PaneModel, TabModel) {
        let snap = TabSnapshot(surface: SurfaceID(rawValue: 1), tabResourceID: ResourceID(rawValue: tabID),
                               kind: conversation == nil ? .pty : .conversation, title: "~",
                               notification: notification, conversation: conversation)
        let pane = PaneSnapshot(id: 1, tabs: [snap])
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: name), name: name, screens: [screen])]))
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"\#(name)","generation":"g1","capabilities":\#(capabilities)}"#.utf8))
        store.noteHandshake(identity)
        let workspace = try #require(store.workspaces.first)
        let paneModel = try #require(workspace.screens.first?.panes.first)
        let tab = try #require(paneModel.tabs.first)
        return (workspace, paneModel, tab)
    }

    /// Transient focus loss (app Cmd-Tab, Command Palette overlay, sidebar click: empty `viewed`)
    /// preserves `viewedTabKeys` so returning to the same tab does not wipe its manual unread mark.
    /// Switching to a different tab and returning clears it under `.focus` (with entry flash), while
    /// `.click` / `.keystroke` / `.never` keep the mark until clicked, typed, or toggled.
    @Test func transientFocusLossKeepsMarkWhileSwitchingTabsRespectsPolicy() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]), keyWindowSource: { nil }, appActiveSource: { true },
                                   heldKeyReplay: { event, _, _ in NSApp?.sendEvent(event) }, memoryPressureSource: ManualMemoryPressureSource())
        let store = services.daemon.store
        let pane = PaneSnapshot(id: 1, tabs: [
            TabSnapshot(surface: 1, tabResourceID: "tab_a", title: "A"),
            TabSnapshot(surface: 2, tabResourceID: "tab_b", title: "B"),
        ])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "ws", name: "ws", screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])])]))
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s1","generation":"g1","capabilities":\#(Self.capabilities)}"#.utf8))
        store.noteHandshake(identity)
        let tabs = try #require(store.workspaces.first?.screens.first?.panes.first?.tabs)
        let tabA = tabs[0], tabB = tabs[1]
        let notifications = services.notifications
        notifications.services = services

        // View tab A, mark it unread.
        notifications.clearTabMarks(entering: [tabA])
        tabA.expectMarkedUnread(true)
        #expect(tabA.markedUnread)

        // Simulate app deactivate / Command Palette open (no viewed tabs), then return to tab A.
        notifications.clearTabMarks(entering: [])
        notifications.clearTabMarks(entering: [tabA])
        #expect(tabA.markedUnread, "transient focus loss (palette / Cmd-Tab) wiped manual unread mark on return")

        // Under `.click` dismissal, navigating away to B and back to A keeps A's manual mark.
        notifications.preferences.dismissal = .click
        notifications.clearTabMarks(entering: [tabB])
        notifications.clearTabMarks(entering: [tabA])
        #expect(tabA.markedUnread, "keyboard focus cleared manual unread mark under click dismissal")

        // Under `.focus` dismissal, navigating to B and back to A clears A's mark and records entry flash.
        notifications.preferences.dismissal = .focus
        notifications.clearTabMarks(entering: [tabB])
        notifications.clearTabMarks(entering: [tabA])
        #expect(!tabA.markedUnread, "returning from another tab did not clear manual unread mark under focus dismissal")
        #expect(notifications.entryReads.contains(tabA.id), "clearing manual unread mark on focus entry skipped dismiss flash")
    }

    /// Toggling unread on a remote tab with an unread notification acknowledges the REMOTE daemon,
    /// never a local tab that happens to share the same `SurfaceID` and `tab.id`.
    @Test func toggleUnreadOnRemoteNotifiedTabAcknowledgesRemoteDaemonOnly() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]), keyWindowSource: { nil }, appActiveSource: { false },
                                   heldKeyReplay: { event, _, _ in NSApp?.sendEvent(event) }, memoryPressureSource: ManualMemoryPressureSource())
        let host = try SSHHost(destination: SSHDestination(parsing: "lawrence@cmux-lawrence.tail1.ts.net")).named("cmux-lawrence")
        let ssh = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                    paths: SSHPaths(root: URL(fileURLWithPath: "/private/tmp/cn-toggle-remote-unused")),
                                    environment: { [:] }, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
        services.machines.add(ssh)
        services.notifications.services = services

        let notif = TabNotification(notification: NotificationID(rawValue: 9), unread: true, level: .info, source: "agent")
        let (_, remotePane, remoteTab) = try Self.makeStoreWithTab(in: ssh.daemon.store, name: "remote", tabID: "tab_forked", notification: notif)
        let (_, _, localTab) = try Self.makeStoreWithTab(in: services.daemon.store, name: "local", tabID: "tab_forked", notification: notif)
        try #require(remoteTab.surface == localTab.surface && remoteTab.id == localTab.id)

        try TabUnreadMark.toggle(remoteTab, pane: remotePane, context: AppActionContext(services: services))
        #expect(!remoteTab.hasUnread, "toggleUnread did not acknowledge the remote tab")
        #expect(localTab.hasUnread, "toggleUnread on a remote tab acknowledged the local tab with the same surface id")
        #expect(services.notifications.log.contains("ack \(remoteTab.id) on \(ssh.daemon.machineID)"))
    }

    /// Opt-in agent chat turn-end ring (`agentFinished`): pressing Cmd-Opt-U clears it on the first press
    /// rather than marking `markedUnread` on top of an already-ringing pane.
    @Test func toggleUnreadClearsAgentFinishedTurnRingOnFirstPress() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]), keyWindowSource: { nil }, appActiveSource: { false },
                                   heldKeyReplay: { event, _, _ in NSApp?.sendEvent(event) }, memoryPressureSource: ManualMemoryPressureSource())
        services.notifications.services = services
        let previousAttention = DesignSettings.shared.attention
        DesignSettings.shared.attention.agentChatRing = .ring
        defer { DesignSettings.shared.attention = previousAttention }

        let conv = ConversationTabRef(agentSession: AgentSessionRef(host: "local", session: "sess-1", harness: "claude"))
        let (workspace, pane, tab) = try Self.makeStoreWithTab(in: services.daemon.store, name: "chat-ws", tabID: "tab_chat", conversation: conv)
        services.notifications.agentFinished[tab.id] = 1 << 62
        #expect(!services.notifications.attentionMarks(for: workspace).isEmpty, "agent chat should ring for finished turn")

        try TabUnreadMark.toggle(tab, pane: pane, context: AppActionContext(services: services))
        #expect(services.notifications.agentFinished[tab.id] == nil, "toggleUnread left agentFinished ring stuck")
        #expect(!tab.markedUnread, "toggleUnread should read the ringing turn instead of marking unread")
        #expect(services.notifications.attentionMarks(for: workspace).isEmpty, "ring stayed after toggleUnread")
    }
}

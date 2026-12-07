import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextFocus
import CmuxNextLayout
import CmuxNextNotifications
@testable import CmuxNextSidebar
import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Consistent notification move-to-top and unread blue dot:
/// - `SidebarDocMachines.moveToTop` moves directly in `SidebarDocStore` at index 0 (no stale sibling anchors,
///   no user undo pollution, unarchiving archived workspaces before moving, stacking back-to-back finishes in order).
/// - Cloud-fronted chats (`CloudFrontedChats`) mirror their unread dot, notification text, and attention ring onto
///   their fronting Mac workspace/tab, route notification move-to-top to the Mac workspace, and clear on interaction.
/// - `isViewed(_:onMachine:)` scopes viewed checks by machine so a focused local tab never auto-acknowledges a remote
///   tab sharing the same id.
@MainActor @Suite(.serialized, .closesItsWindows) struct NotificationConsistentMoveToTopTests {
    private static let session = "s-local"

    private final class FakeSidebarDocRemote: SidebarDocRemote {
        let initial: Data
        var applied: [Data] = []
        var isAvailable: Bool { true }
        init(document: Data) { self.initial = document }
        func get() async throws -> Data { initial }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { reply }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { reply }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { reply }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { reply }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply {
            applied.append(ops)
            return reply
        }
        private var reply: SidebarDocReply { SidebarDocReply(revision: 2, inverse: Data("[]".utf8)) }
    }

    private static func workspace(_ handle: UInt64, id: String, name: String, pinned: Bool = false, unread: Bool = false) -> WorkspaceSnapshot {
        var tab = TabSnapshot(surface: SurfaceID(rawValue: handle), kind: .conversation, title: name)
        tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "local", session: "s-\(id)", harness: "claude"))
        if unread {
            tab.notification = TabNotification(notification: NotificationID(rawValue: handle), unread: true, level: .info, source: "agent")
        }
        let screen = ScreenSnapshot(id: ScreenID(rawValue: handle), layout: .leaf(PaneID(rawValue: handle)),
                                    panes: [PaneSnapshot(id: PaneID(rawValue: handle), tabs: [tab])])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: handle), key: WorkspaceKey(rawValue: id),
                                 resourceID: ResourceID(rawValue: id), name: name, screens: [screen], pinned: pinned)
    }

    private static func loadDoc(_ json: String, stores: [DaemonStore]) async throws -> (SidebarDocStore, FakeSidebarDocRemote, SidebarDocMachines) {
        let remote = FakeSidebarDocRemote(document: Data(json.utf8))
        let docStore = SidebarDocStore(remote: remote)
        docStore.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { docStore.isActive }
        try #require(docStore.isActive)
        let machines = SidebarDocMachines(document: { docStore }, stores: { stores }, machine: { _ in stores.first })
        docStore.show(live: machines.liveRefs())
        return (docStore, remote, machines)
    }

    private static func looseOrder(in docStore: SidebarDocStore, session: String = session) -> [String] {
        (docStore.shown?.machines[session] ?? []).compactMap { node in
            if case let .workspace(ref, _) = node { return ref.workspaceID }
            if case let .group(group) = node { return "group:\(group.id)" }
            return nil
        }
    }

    private static func groupMembers(_ groupID: String, in docStore: SidebarDocStore, session: String = session) -> [String] {
        for node in docStore.shown?.machines[session] ?? [] {
            if case let .group(group) = node, group.id == groupID {
                return group.members.map(\.workspaceID)
            }
        }
        return []
    }

    @Test func backToBackNotificationMovesStackInExactArrivalOrderWithoutUndoOrToasts() async throws {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(registryID: Self.session, workspaces: [
            Self.workspace(1, id: "ws_a", name: "A"),
            Self.workspace(2, id: "ws_b", name: "B"),
            Self.workspace(3, id: "ws_c", name: "C"),
        ]))
        let json = #"""
        {"revision":"1","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
         "items":[{"id":"itm_a","section":"sec_m_s-local","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_a"}}},
                  {"id":"itm_b","section":"sec_m_s-local","order":"b","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_b"}}},
                  {"id":"itm_c","section":"sec_m_s-local","order":"c","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_c"}}}]}
        """#
        let (docStore, _, machines) = try await Self.loadDoc(json, stores: [store])
        var undoCount = 0, refusedCount = 0
        docStore.onUndoPending = { _ in undoCount += 1; return nil }
        docStore.onUndoable = { _, _, _ in undoCount += 1 }
        docStore.onRefused = { _ in refusedCount += 1 }

        let wsB = try #require(store.workspace(id: "ws_b"))
        let wsC = try #require(store.workspace(id: "ws_c"))
        #expect(machines.moveToTop(workspace: wsB, session: Self.session))
        #expect(Self.looseOrder(in: docStore) == ["ws_b", "ws_a", "ws_c"])
        // A second notification right after must land above B, not behind a stale first-row anchor.
        #expect(machines.moveToTop(workspace: wsC, session: Self.session))
        #expect(Self.looseOrder(in: docStore) == ["ws_c", "ws_b", "ws_a"])
        // Moving an already-first workspace is a clean no-op.
        #expect(!machines.moveToTop(workspace: wsC, session: Self.session))
        #expect(undoCount == 0, "automatic notification moves must not push onto Undo")
        #expect(refusedCount == 0, "automatic notification moves must not trigger refusal toasts")
    }

    @Test func archivedWorkspaceUnarchivesAndMovesToTop() async throws {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(registryID: Self.session, workspaces: [
            Self.workspace(1, id: "ws_a", name: "A"),
            Self.workspace(2, id: "ws_archived", name: "Archived"),
        ]))
        let json = #"""
        {"revision":"1","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
         "items":[{"id":"itm_a","section":"sec_m_s-local","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_a"}}},
                  {"id":"itm_archived","section":"sec_m_s-local","order":"b","extra":{"archived":true},
                   "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_archived"}}}]}
        """#
        let (docStore, remote, machines) = try await Self.loadDoc(json, stores: [store])
        #expect(docStore.shown?.archived.contains("itm_archived") == true)

        let wsArchived = try #require(store.workspace(id: "ws_archived"))
        #expect(machines.moveToTop(workspace: wsArchived, session: Self.session))
        #expect(Self.looseOrder(in: docStore) == ["ws_archived", "ws_a"])
        #expect(docStore.shown?.archived.contains("itm_archived") == false)
        await RapidWorkspaceCreateTests.wait(within: .seconds(5)) { !remote.applied.isEmpty }
        let firstApplied = try #require(remote.applied.first)
        let ops = try #require(JSONSerialization.jsonObject(with: firstApplied) as? [[String: Any]])
        #expect(ops.map { $0["op"] as? String } == ["unarchive", "move"])
    }

    @Test func groupedWorkspaceStaysInGroupAfterPinnedMemberAndPinnedWorkspaceStaysPut() async throws {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(registryID: Self.session, workspaces: [
            Self.workspace(1, id: "ws_pin", name: "Pinned", pinned: true),
            Self.workspace(2, id: "ws_gpin", name: "GroupPinned"),
            Self.workspace(3, id: "ws_g1", name: "G1"),
            Self.workspace(4, id: "ws_g2", name: "G2"),
            Self.workspace(5, id: "ws_unplaced", name: "Unplaced"),
        ]))
        let json = #"""
        {"revision":"1","sections":[{"id":"sec_pinned","kind":{"type":"pinned"}},
                                    {"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
         "items":[{"id":"itm_pin","section":"sec_pinned","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_pin"}}},
                  {"id":"grp_1","section":"sec_m_s-local","order":"a","body":{"type":"group","name":"Work"}},
                  {"id":"itm_gpin","section":"sec_m_s-local","parent":"grp_1","order":"a","extra":{"pinned":true},
                   "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_gpin"}}},
                  {"id":"itm_g1","section":"sec_m_s-local","parent":"grp_1","order":"b",
                   "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_g1"}}},
                  {"id":"itm_g2","section":"sec_m_s-local","parent":"grp_1","order":"c",
                   "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_g2"}}}]}
        """#
        let (docStore, remote, machines) = try await Self.loadDoc(json, stores: [store])

        let wsPin = try #require(store.workspace(id: "ws_pin"))
        let wsGPin = try #require(store.workspace(id: "ws_gpin"))
        let wsG2 = try #require(store.workspace(id: "ws_g2"))
        let wsUnplaced = try #require(store.workspace(id: "ws_unplaced"))
        // Pinned workspace in Pinned band and pinned-in-group workspace stay put.
        #expect(!machines.moveToTop(workspace: wsPin, session: Self.session))
        #expect(!machines.moveToTop(workspace: wsGPin, session: Self.session))
        // Grouped member moves to first unpinned slot inside its group.
        #expect(machines.moveToTop(workspace: wsG2, session: Self.session))
        #expect(Self.groupMembers("grp_1", in: docStore) == ["ws_gpin", "ws_g2", "ws_g1"])
        // Already first unpinned member in its group is a no-op.
        #expect(!machines.moveToTop(workspace: wsG2, session: Self.session))
        // Unplaced workspace adopts and moves to index 0 of its machine section in one apply.
        let beforeApplied = remote.applied.count
        #expect(machines.moveToTop(workspace: wsUnplaced, session: Self.session))
        #expect(Self.looseOrder(in: docStore).first == "ws_unplaced")
        await RapidWorkspaceCreateTests.wait(within: .seconds(5)) { remote.applied.count > beforeApplied }
        let lastApplied = try #require(remote.applied.last)
        let ops = try #require(JSONSerialization.jsonObject(with: lastApplied) as? [[String: Any]])
        #expect(ops.map { $0["op"] as? String } == ["adopt", "move"])
    }

    private final class StubTopPageProvider: InternalPageProvider {
        let page: InternalPageID = .history
        let title = "History"
        let symbol = "clock"
        func makeView(for key: String, in window: WindowController?) -> NSView { NSView() }
    }

    @Test func cloudFrontedChatShowsBlueDotOnMacRowAndRoutesNotificationMoveToTopAndAck() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.notifications.services = services
        let design = DesignSettings.shared
        let beforeAttention = design.attention
        defer { design.attention = beforeAttention }
        design.attention = AttentionSettings()

        let local = services.machines.local
        local.store.apply(snapshot: DaemonTree(registryID: Self.session, workspaces: [
            Self.workspace(1, id: "ws_top", name: "Top"),
            Self.workspace(2, id: "ws_mac", name: "Mac Fronting Cloud"),
        ]))
        let cloud = CloudTestLink.session(id: "vm-cloud-1", name: "Cloud VM")
        let cloudIdentity = try JSONDecoder().decode(
            DaemonIdentity.self,
            from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-cloud","generation":"g1","capabilities":["notification-ack-v1","workspace-registry-v1"]}"#.utf8)
        )
        cloud.daemon.store.noteHandshake(cloudIdentity)
        cloud.daemon.store.connectionState = .connected(cloudIdentity)
        services.machines.add(cloud)
        cloud.daemon.store.apply(snapshot: DaemonTree(registryID: "s-cloud", workspaces: [
            Self.workspace(10, id: "ws_cloud", name: "cloud-hidden", unread: true),
        ]))
        let macWorkspace = try #require(local.store.workspace(id: "ws_mac"))
        let macTab = try #require(local.store.tab(surface: SurfaceID(rawValue: 2)))
        let cloudTab = try #require(cloud.daemon.store.tab(surface: SurfaceID(rawValue: 10)))

        // Front the Cloud chat in place inside the Mac tab (holding ws_cloud out of windows).
        let macKey = AgentTabKey(machine: local.machineID, key: macTab.id)
        services.agentTabs.frontedChats.front(macKey, with: CloudFrontedChats.Front(machine: "vm-cloud-1", key: cloudTab.id, workspace: "ws_cloud"))

        let wire = #"{"notification":10,"title":"Claude finished","body":"All tests pass","level":"info","source":"agent","surface":10}"#
        let note = try JSONDecoder().decode(DaemonNotification.self, from: Data(wire.utf8))
        cloud.daemon.store.apply(.notification(note))

        // 1. Sidebar row for ws_mac shows the blue unread dot, tab unread, and notification text even though ws_mac.unreadCount == 0.
        #expect(macWorkspace.unreadCount == 0)
        #expect(CloudFrontedChats.showsUnreadDot(macWorkspace, services: services))
        let row = SidebarMapping.shared.row(
            macWorkspace, machine: .local, showsUnread: true,
            notificationText: { services.machines.daemon(forTab: $0).store.notificationText(for: $0) },
            frontedTab: { CloudFrontedChats.shown(by: $0, services: services) }
        )
        #expect(row.unread == .count(1), "Mac workspace fronting an unread Cloud chat must show the blue unread dot")
        #expect(row.tabs.first?.isUnread == true, "fronting Mac tab must show unread in the tab list")
        #expect(row.notificationText == "All tests pass")

        // 2. Attention marks on ws_mac pick up the fronted Cloud tab's unread ring.
        let notifications = services.notifications
        #expect(notifications.attentionMarks(for: macWorkspace).count == 1)

        // 3. Arriving notification for ws_cloud resolves to ws_mac and moves ws_mac to the top of SidebarDoc.
        let docJSON = #"""
        {"revision":"1","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
         "items":[{"id":"itm_top","section":"sec_m_s-local","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_top"}}},
                  {"id":"itm_mac","section":"sec_m_s-local","order":"b","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_mac"}}}]}
        """#
        let (docStore, _, _) = try await Self.loadDoc(docJSON, stores: [local.store, cloud.daemon.store])
        services.sidebarDoc.store = docStore
        notifications.desktopPostingEnabled = false
        let cloudLocated = try #require(notifications.locate(surface: SurfaceID(rawValue: 10), in: cloud.daemon.store))
        notifications.arrive(note, located: cloudLocated, visibility: TerminalVisibility(tabSelected: false, paneOnScreen: false, windowShown: false, appActive: false), machine: "vm-cloud-1")
        #expect(Self.looseOrder(in: docStore) == ["ws_mac", "ws_top"], "Cloud-fronted chat finish must move the fronting Mac workspace to the top")

        // 4. Focusing the fronting Mac tab acknowledges the Cloud tab and clears the blue dot.
        notifications.interacted(.focus, tab: macTab)
        #expect(!cloudTab.hasUnread, "interacting with the fronting Mac tab must acknowledge the Cloud tab")
        #expect(!CloudFrontedChats.showsUnreadDot(macWorkspace, services: services))
    }

    @Test func crossMachineViewedCheckDoesNotAutoAcknowledgeRemoteTabWithSameID() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.notifications.services = services
        services.appActiveSource = { true }
        let local = services.machines.local
        local.store.apply(snapshot: DaemonTree(registryID: Self.session, workspaces: [
            Self.workspace(1, id: "ws_local", name: "Local"),
        ]))
        let cloud = CloudTestLink.session(id: "vm-cloud-1", name: "Cloud VM")
        let cloudIdentity = try JSONDecoder().decode(
            DaemonIdentity.self,
            from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-cloud","generation":"g1","capabilities":["notification-ack-v1"]}"#.utf8)
        )
        cloud.daemon.store.noteHandshake(cloudIdentity)
        cloud.daemon.store.connectionState = .connected(cloudIdentity)
        services.machines.add(cloud)
        cloud.daemon.store.apply(snapshot: DaemonTree(registryID: "s-cloud", workspaces: [
            Self.workspace(1, id: "ws_remote", name: "Remote", unread: true),
        ]))
        let localTab = try #require(local.store.tab(surface: SurfaceID(rawValue: 1)))
        let remoteTab = try #require(cloud.daemon.store.tab(surface: SurfaceID(rawValue: 1)))
        #expect(localTab.id == remoteTab.id, "fixture: both daemons assign the same tab id")

        // Focus localTab in a key window so isViewed(localTab.id, onMachine: local) is genuinely true.
        let controller = services.windows.makeController(for: WindowRegistry.Window(id: "win-local", workspaceIDs: ["ws_local"]))
        defer { controller.teardown(); controller.window?.close() }
        controller.state.workspaceID = "ws_local"
        controller.showWorkspace(requested: "ws_local")
        let localPane = try #require(local.store.pane(holding: localTab))
        controller.focus.send(.windowKey(true))
        controller.focus.send(.focusPane(localPane.id, source: .mouse))
        controller.focus.send(.selectTab(pane: localPane.id, tab: localTab.id, source: .mouse))
        try await PinnedPageTests.until({ controller.focus.state.windowKey && controller.focus.state.pane == localPane.id })

        let notifications = services.notifications
        #expect(notifications.isViewed(localTab.id, onMachine: local.machineID), "fixture: local tab must be viewed")
        #expect(!notifications.isViewed(remoteTab.id, onMachine: "vm-cloud-1"), "same tab id on another machine must not count as viewed")
        let wire = #"{"notification":1,"title":"Claude finished","body":"","level":"info","source":"agent","surface":1}"#
        let note = try JSONDecoder().decode(DaemonNotification.self, from: Data(wire.utf8))
        let located = try #require(notifications.locate(surface: SurfaceID(rawValue: 1), in: cloud.daemon.store))
        notifications.arrive(note, located: located, visibility: TerminalVisibility(tabSelected: false, paneOnScreen: false, windowShown: false, appActive: true), machine: "vm-cloud-1")
        #expect(remoteTab.hasUnread, "remote notification must stay unread when not viewed on its own machine")
        #expect(notifications.desktop.posted.last?.id == "cmux-notification-1@vm-cloud-1")
    }

    @Test func workspaceCoveredByTopPageStillMovesToTopOnNotification() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.notifications.services = services
        services.pages.register(StubTopPageProvider())
        let design = DesignSettings.shared
        let beforeAttention = design.attention
        defer { design.attention = beforeAttention }
        design.attention = AttentionSettings()

        let local = services.machines.local
        local.store.apply(snapshot: DaemonTree(registryID: Self.session, workspaces: [
            Self.workspace(1, id: "ws_first", name: "First"),
            Self.workspace(2, id: "ws_covered", name: "Covered"),
        ]))
        let docJSON = #"""
        {"revision":"1","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
         "items":[{"id":"itm_first","section":"sec_m_s-local","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_first"}}},
                  {"id":"itm_covered","section":"sec_m_s-local","order":"b","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws_covered"}}}]}
        """#
        let (docStore, _, _) = try await Self.loadDoc(docJSON, stores: [local.store])

        let controller = services.windows.makeController(for: WindowRegistry.Window(id: "win-top-page", workspaceIDs: ["ws_covered"]))
        defer { controller.teardown(); controller.window?.close() }
        // Set the fixture document store after makeController, which initializes lazy `sidebarLayout` (`sidebarDoc.start`).
        services.sidebarDoc.store = docStore
        controller.state.workspaceID = "ws_covered"
        controller.showWorkspace(requested: "ws_covered")

        let covered = try #require(local.store.workspace(id: "ws_covered"))
        // While shown directly without a top page, ws_covered stays put.
        #expect(controller.shownTopPage == nil)
        services.notifications.moveToTop(covered, finishedTurn: true, daemon: local)
        #expect(Self.looseOrder(in: docStore) == ["ws_first", "ws_covered"])

        // When a top page (History/Settings/Home) covers ws_covered, a notification must move ws_covered to the top.
        #expect(controller.showTopPage(.page(.history)))
        controller.state.page = .page(.history)
        #expect(controller.shownTopPage == .page(.history))
        services.notifications.moveToTop(covered, finishedTurn: true, daemon: local)
        #expect(Self.looseOrder(in: docStore) == ["ws_covered", "ws_first"])
    }
}

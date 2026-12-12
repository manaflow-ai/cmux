import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
@testable import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Testing

/// Leo 2026-11-29, of a pinned workspace in the sidebar's Pinned: "nor can i do anything with right clicking the workspace".
/// Its right-click showed the generic item menu (Hide Label, Remove from Sidebar), because the menu asked the pin stores,
/// which read it unpinned, instead of what the sidebar draws. A tile drawn in Pinned has its workspace's menu, with
/// Pin/Unpin Workspace, whatever the stores answer.
@MainActor @Suite(.serialized) struct PinnedTileMenuTests {
    static let session = "pinned-tile-menu"
    static let resource = "ws_00000000000000000000000000000077"

    /// A bridge whose machines hold one open workspace (its daemon flag unpinned, no sidebar document) and whose sidebar
    /// draws it as the tile `itm_pin` in Pinned when `drawnPinned`, else in a custom section.
    static func bridge(drawnPinned: Bool) throws -> (SidebarBridge, LayoutItemID, String) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"pin-menu","workspace_key":"pin-menu-home"}"#.utf8))
        let bridge = SidebarBridge(services: services, state: WindowState(record: record))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, kind: .pty, cwd: nil)])])
        let workspace = WorkspaceSnapshot(id: 1, key: nil, resourceID: ResourceID(rawValue: resource), name: "same-view-probe", screens: [screen], pinned: false)
        services.machines.local.store.apply(snapshot: DaemonTree(registryID: session, workspaces: [workspace]))
        let item = LayoutItem(id: LayoutItemID("itm_pin"), ref: .workspace("\(session):\(resource)"))
        let section = drawnPinned ? SidebarLayoutDocument.pinnedSection(items: [item])
            : LayoutSection(id: LayoutSectionID("sec_custom"), region: .top, look: .builtIn, arrangement: .list, items: [item])
        bridge.model.layout = SidebarLayoutDocument(sections: [section])
        let id = services.machines.local.store.workspaces.first?.id ?? ""
        return (bridge, item.id, id)
    }

    static func actions(_ menu: NSMenu?) -> [String] {
        (menu?.items ?? []).flatMap { item -> [String] in
            let own = (item.representedObject as? ActionMenuPayload).map { [$0.id.rawValue] } ?? []
            return own + actions(item.submenu)
        }
    }

    @Test func aTileDrawnInPinnedHasItsWorkspaceMenuWhateverTheStoresSay() throws {
        let (bridge, item, workspace) = try Self.bridge(drawnPinned: true)
        #expect(!workspace.isEmpty, "the fixture's workspace did not open")
        #expect(bridge.pinnedWorkspaceID(ofItem: item) == SidebarWorkspaceID(workspace),
                "a tile drawn in Pinned does not read as a pinned workspace, so its right-click is the item menu")
        let actions = Self.actions(bridge.contextMenu(for: .layoutItem(item)))
        #expect(actions.contains("palette.toggleWorkspacePin"), "the Pinned tile's right-click has no Pin/Unpin Workspace: \(actions)")
        #expect(!actions.contains("sidebar.item.remove"), "the Pinned tile's right-click is the item menu: \(actions)")
    }

    /// Outside Pinned a workspace tile the stores read unpinned keeps its item menu, as before.
    @Test func aTileOutsidePinnedKeepsItsItemMenu() throws {
        let (bridge, item, _) = try Self.bridge(drawnPinned: false)
        #expect(bridge.pinnedWorkspaceID(ofItem: item) == nil, "an unpinned tile outside Pinned reads as pinned")
    }
}

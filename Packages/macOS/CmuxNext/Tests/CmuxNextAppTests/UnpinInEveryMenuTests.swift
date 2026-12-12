import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextSidebar
import Foundation
import Testing

/// Leo 2026-11-29: "i mean it needs to be able to unpin from the menu since you can pin workspaces but there also needs to be
/// the option to unpin". A thing in the sidebar's Pinned that is not an open workspace (a closed workspace, a link) had no
/// Unpin in its right-click: only Remove from Sidebar, untitled as an unpin. Now every item in Pinned leads its menu with
/// Unpin, and choosing it takes the item out of Pinned. A screen's Pin row names its result (Pin Screen / Unpin Screen).
@MainActor @Suite(.serialized) struct UnpinInEveryMenuTests {
    nonisolated static let closed = LayoutItem(id: LayoutItemID("itm_closed"), ref: .workspace("s-local:ws_closed"))
    nonisolated static let link = LayoutItem(id: LayoutItemID("itm_link"), ref: .url("https://example.com/"))
    nonisolated static let custom = LayoutItem(id: LayoutItemID("itm_custom"), ref: .url("https://example.org/"))

    /// Pinned holds a closed workspace and a link; a custom section holds another link. No workspace is open.
    static func fixture() throws -> (AppServices, SidebarBridge) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.sidebarLayout = SidebarLayoutService(prototypeEnabled: { true })
        AppActions.bind(services)
        try services.sidebarLayout.send(.sectionAdd(SidebarLayoutDocument.pinnedSection(items: [closed, link]), index: 1))
        try services.sidebarLayout.send(.sectionAdd(LayoutSection(id: LayoutSectionID("sec_custom"), region: .top, look: .builtIn,
                                                                  arrangement: .list, items: [custom]), index: 2))
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"unpin-menu","workspace_key":"unpin-menu-home"}"#.utf8))
        let bridge = SidebarBridge(services: services, state: WindowState(record: record))
        bridge.model.layout = services.sidebarLayout.document
        return (services, bridge)
    }

    static func pinnedIDs(_ services: AppServices) -> [LayoutItemID] {
        services.sidebarLayout.document.section(SidebarLayoutDocument.pinnedSectionID)?.items.map(\.id) ?? []
    }

    /// The menu's first row, when it is the item's Unpin.
    static func unpinRow(_ menu: NSMenu?) -> NSMenuItem? {
        guard let first = menu?.items.first, ActionRegistry.menuRun(of: first)?.id == "sidebar.item.remove" else { return nil }
        return first
    }

    @Test(arguments: [closed, link])
    func rightClickingAPinnedItemOffersUnpinAndChoosingItUnpins(_ pinned: LayoutItem) async throws {
        let (services, bridge) = try Self.fixture()
        let menu = bridge.contextMenu(for: .layoutItem(pinned.id))
        let row = try #require(Self.unpinRow(menu), "the Pinned item's right-click has no Unpin first: \(menu?.items.map(\.title) ?? [])")
        #expect(row.title == (pinned.ref.kind == LayoutItemRef.workspaceKind ? PinStrings.unpinWorkspace : PinStrings.unpin))
        #expect(menu?.items.filter { ActionRegistry.menuRun(of: $0)?.id == "sidebar.item.remove" }.count == 1, "Unpin shows twice")
        try #require(menu).performActionForItem(at: 0)
        #expect(!Self.pinnedIDs(services).contains(pinned.id), "choosing Unpin left the item in Pinned: \(Self.pinnedIDs(services))")
    }

    /// Outside Pinned an item's menu gains no Unpin.
    @Test func anItemOutsidePinnedHasNoUnpin() throws {
        let (_, bridge) = try Self.fixture()
        #expect(Self.unpinRow(bridge.contextMenu(for: .layoutItem(Self.custom.id))) == nil)
    }

    @Test func aScreensPinRowNamesItsResult() throws {
        let (services, _) = try Self.fixture()
        let tree = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, kind: .pty, cwd: nil)])])
        services.machines.local.store.apply(snapshot: DaemonTree(registryID: "s-local", workspaces: [WorkspaceSnapshot(id: 1, key: nil, resourceID: "ws_s", name: "s", screens: [tree])]))
        let screen = try #require(services.machines.local.store.workspaces.first?.screens.first)
        let title = { services.registry.action(for: "screen.togglePin")?.targetTitle?(ActionInvocation(target: ActionTargetRef(kind: .screen, id: screen.id))) }
        #expect(title() == PinStrings.pinScreen)
        screen.pinned = true
        #expect(title() == PinStrings.unpinScreen)
    }
}

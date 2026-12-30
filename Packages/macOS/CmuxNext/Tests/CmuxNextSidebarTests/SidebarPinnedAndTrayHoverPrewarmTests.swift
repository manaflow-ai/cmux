import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Wave 12: hovering a pinned workspace block item or a Needs You tray row must forward
/// `onHoverWorkspace` and `onHoverTab` so workspace prewarm, agent chat prefetch, and browser
/// hover-wake activate before click, and clear cleanly when leaving or when the item disappears.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarPinnedAndTrayHoverPrewarmTests {
    private static let pinA = WorkspaceID("ws-pin-a")
    private static let pinB = WorkspaceID("ws-pin-b")
    private static let tabA = TabID("tab-pin-a")
    private static let tabB = TabID("tab-pin-b")
    private static let itemA = LayoutItem(id: LayoutItemID("itm_pin_a"), ref: .workspace("local:ws-pin-a"))
    private static let itemB = LayoutItem(id: LayoutItemID("itm_pin_b"), ref: .workspace("local:ws-pin-b"))

    private static func makePinnedSidebar() -> (list: SidebarListView, window: NSWindow) {
        _ = NSApplication.shared
        let pinnedSection = SidebarSection(kind: .custom(SidebarCustomSection(id: SidebarDocStore.pinnedSection)), nodes: [])
        let model = SidebarModel(sections: [pinnedSection], activeWorkspaceID: nil)
        let list = SidebarListView(model: model)

        var wsA = SidebarWorkspace(id: pinA, title: "Alpha", branch: "main")
        wsA.focusedTab = tabA
        var wsB = SidebarWorkspace(id: pinB, title: "Beta", branch: "dev")
        wsB.focusedTab = tabB

        var infoA = SidebarItemInfo(title: wsA.title, symbol: "textformat")
        infoA.textOnly = true
        infoA.workspace = pinA
        infoA.workspaceRow = wsA
        var infoB = SidebarItemInfo(title: wsB.title, symbol: "textformat")
        infoB.textOnly = true
        infoB.workspace = pinB
        infoB.workspaceRow = wsB

        let section = SidebarLayoutDocument.pinnedSection(items: [itemA, itemB])
        list.blocks = SidebarListBlocks(
            sections: [section.id.rawValue: section],
            infos: [itemA.id: infoA, itemB.id: infoB],
            collapsed: [],
            look: .quiet,
            metrics: .standard,
            drawsLines: false,
            appHeights: [:],
        )

        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 240, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        window.contentView = list
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        return (list, window)
    }

    private static func middle(of itemID: LayoutItemID, in list: SidebarListView) throws -> NSPoint {
        let view = try #require(list.blockRegions.lazy.compactMap { $0.itemViews[itemID] }.first, "missing pinned item view")
        return view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    @Test func hoveringPinnedWorkspaceBlockItemsForwardsWorkspaceAndTabPrefetch() throws {
        let (list, window) = Self.makePinnedSidebar()
        defer {
            window.contentView = nil
            window.closeAfterTest()
        }
        var workspaces: [WorkspaceID?] = []
        var tabs: [TabID?] = []
        list.onHoverWorkspace = { workspaces.append($0) }
        list.onHoverTab = { tabs.append($0) }

        let midA = try Self.middle(of: Self.itemA.id, in: list)
        list.updateHover(midA)
        #expect(workspaces.last == Self.pinA)
        #expect(tabs.last == Self.tabA)

        // Moving to a sibling pinned workspace inside the same block must update hover targets.
        let midB = try Self.middle(of: Self.itemB.id, in: list)
        list.updateHover(midB)
        #expect(workspaces.last == Self.pinB)
        #expect(tabs.last == Self.tabB)

        // Unpinning/removing the hovered pinned workspace clears hover prefetch without leaking.
        let sectionOnlyA = SidebarLayoutDocument.pinnedSection(items: [Self.itemA])
        let existingInfos = try #require(list.blocks?.infos)
        list.blocks = SidebarListBlocks(
            sections: [sectionOnlyA.id.rawValue: sectionOnlyA],
            infos: [Self.itemA.id: try #require(existingInfos[Self.itemA.id])],
            collapsed: [],
            look: .quiet,
            metrics: .standard,
            drawsLines: false,
            appHeights: [:],
        )
        list.refreshHoverTab()
        #expect(list.hoveredBlockWorkspace == nil)
        #expect((workspaces.last ?? nil) == nil)
        #expect((tabs.last ?? nil) == nil)

        // Re-hovering A and leaving clears cleanly.
        list.updateHover(midA)
        #expect(workspaces.last == Self.pinA)
        list.setHovered(nil)
        #expect((workspaces.last ?? nil) == nil)
        #expect((tabs.last ?? nil) == nil)
    }

    @Test func hoveringNeedsYouTrayRowForwardsReordersAndClearsWhenHidden() {
        let trayView = SidebarNeedsYouTrayView()
        var hovered: [WorkspaceID?] = []
        trayView.onHover = { hovered.append($0) }

        let item1 = SidebarNeedsYouItem(id: Self.pinA, title: "Alpha", path: [], reason: .waiting)
        let item2 = SidebarNeedsYouItem(id: Self.pinB, title: "Beta", path: [], reason: .failed)
        var tray = SidebarNeedsYou()
        tray.items = [item1, item2]
        trayView.show(tray)

        trayView.rows[0].onHover?(true)
        #expect(hovered.last == Self.pinA)

        // Reordering [A, B] -> [B, A] while still hovering row 0 reconciles hoveredID to B immediately.
        var reordered = SidebarNeedsYou()
        reordered.items = [item2, item1]
        trayView.show(reordered)
        #expect(trayView.hoveredID == Self.pinB)
        #expect(hovered.last == Self.pinB)

        // Hovering row 1 (now A) and shrinking tray to 1 item clears hover without leaking.
        trayView.rows[1].onHover?(true)
        #expect(hovered.last == Self.pinA)
        var shrunk = SidebarNeedsYou()
        shrunk.items = [item2]
        trayView.show(shrunk)
        #expect(trayView.hoveredID == nil)
        #expect((hovered.last ?? nil) == nil)

        // Hovering and leaving explicitly clears hover.
        trayView.rows[0].onHover?(true)
        #expect(hovered.last == Self.pinB)
        trayView.rows[0].onHover?(false)
        #expect((hovered.last ?? nil) == nil)
    }
}

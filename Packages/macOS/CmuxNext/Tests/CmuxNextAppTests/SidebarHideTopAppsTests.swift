import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Hide Sidebar Parts Until Hover (`sidebar.minimalMode`). On the sidebar document the sections pinned above the
/// workspaces (Chief, the App Store, pinned workspaces) draw in the list as blocks, not in the band above it, so Top
/// Apps faded an empty band and hid nothing. The list now fades those blocks with the band; a section that draws after
/// the list keeps showing (user 2026-12-08: "what is top and bottom?").
@MainActor @Suite(.closesItsWindows, .serialized) struct SidebarHideTopAppsTests {
    static let home = LayoutItem(id: LayoutItemID("itm_hide_home"), ref: .builtIn(.home))
    static let later = LayoutItem(id: LayoutItemID("itm_hide_later"), ref: .workspace("local:ws-hide-later"))
    static let top = LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, arrangement: .list,
                                   items: [home])
    static let after = LayoutSection(id: LayoutSectionID("sec_hide_after"), region: .middle, look: .builtIn, arrangement: .list,
                                     items: [later])

    static func list() -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: top.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(machine), nodes: [
                .workspace(SidebarWorkspace(id: WorkspaceID("ws-hide-one"), title: "One")),
            ]),
            SidebarSection(kind: .custom(SidebarCustomSection(id: after.id.rawValue)), nodes: []),
        ])
        let list = SidebarListView(model: model)
        var laterInfo = SidebarItemInfo(title: "Later", symbol: "textformat")
        laterInfo.textOnly = true
        list.blocks = SidebarListBlocks(sections: [top.id.rawValue: top, after.id.rawValue: after],
                                        infos: [home.id: SidebarItemInfo.fallback(for: home), later.id: laterInfo], collapsed: [],
                                        look: .quiet, metrics: .standard, drawsLines: false, appHeights: [:])
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        return (list, window)
    }

    /// What the hover fade does to the list (`SidebarView.setChromeRevealed`), without its animation.
    static func fade(_ list: SidebarListView, to alpha: CGFloat) {
        list.aboveBlocksAlpha = alpha
        for region in list.aboveBlockRegions { region.alphaValue = alpha }
    }

    static func alpha(_ list: SidebarListView, _ section: LayoutSection) throws -> CGFloat {
        let view = try #require(list.rowViews[.block(section.id.rawValue)] as? SidebarBlockRowView, "\(section.id) drew no block")
        return view.region.alphaValue
    }

    @Test func topAppsFadeTheBlocksAboveTheWorkspacesOnly() throws {
        let (list, window) = Self.list()
        defer { window.close() }
        #expect(list.blocks?.isAbove(Self.top.id.rawValue) == true)
        #expect(list.blocks?.isAbove(Self.after.id.rawValue) == false)
        #expect(list.aboveBlockRegions.count == 1, "the fade reaches other blocks than the top section's")
        #expect(try Self.alpha(list, Self.top) == 1 && Self.alpha(list, Self.after) == 1)
        Self.fade(list, to: 0)
        #expect(try Self.alpha(list, Self.top) == 0, "Top Apps left Chief and the App Store showing")
        #expect(try Self.alpha(list, Self.after) == 1, "Top Apps hid a section after the list")
        // A reload configures the blocks again: they keep the fade until the pointer comes back.
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        #expect(try Self.alpha(list, Self.top) == 0)
        Self.fade(list, to: 1)
        #expect(try Self.alpha(list, Self.top) == 1)
    }

    /// What each stored value hides with the pointer away, and that the pointer over the sidebar shows it all.
    @Test func eachChoiceHidesItsParts() {
        for mode in SidebarMinimalMode.allCases {
            let away = SidebarChromeReveal(revealed: false, minimalMode: mode, controlsOnHover: false, spacesVisibility: .hover)
            #expect((away.topBand == 0) == mode.hidesTop, "\(mode): top")
            #expect((away.bottomBand == 0) == mode.hidesBottom, "\(mode): bottom")
            // The bottom bar: the account button and Search go with the band below the list.
            #expect((away.footer == 0) == mode.hidesBottom, "\(mode): account and Search")
            let over = SidebarChromeReveal(revealed: true, minimalMode: mode, controlsOnHover: false, spacesVisibility: .hover)
            #expect(over.topBand == 1 && over.bottomBand == 1 && over.footer == 1, "\(mode): hover left a part hidden")
        }
    }
}

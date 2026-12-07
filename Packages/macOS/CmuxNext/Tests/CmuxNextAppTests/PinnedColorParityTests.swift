import AppKit
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxTheme
import QuartzCore
import Testing

/// Lawrence 2026-12-06: "workspaces/tab color needs to apply to pinned workspaces/screens/tabs properly". A colored
/// workspace, screen or tab draws its color the same way pinned or not: the glass tint (`workspaceColors.indicatorStyle`
/// `glass`, the default since #75022), stepped up when selected, in light and dark. A pinned workspace is drawn by the
/// band's item row (`SidebarItemRowView`), not the list's `WorkspaceRowView`; #75022 gave the list row the glass and left
/// the pinned row on the old color dot (and no color at all for a workspace with a color and no icon), so pinning a
/// colored workspace turned its tint off. Pinned and unpinned screens and tabs are both `TabCell`s (the tab bar and the
/// screen bar) or rows of the vertical tab list; they are held to the same rule here.
@MainActor @Suite(.serialized, .closesItsWindows) struct PinnedColorParityTests {
    nonisolated enum Appearance: String, CaseIterable, Sendable { case dark, light }

    static let pinnedItem = LayoutItem(id: LayoutItemID("itm_pinned_color"), ref: .workspace("local:ws-pinned-color"))
    static let pinnedID = CmuxNextSidebar.WorkspaceID("ws-pinned-color"), listID = CmuxNextSidebar.WorkspaceID("ws-list-color")

    /// The pinned item as the mapping makes it (`SidebarMapping.tileInfos`): a colored workspace's row carries the
    /// color and its swatch icon.
    static func pinnedInfo(color: GroupColor, icon: WorkspaceIcon?, active: Bool) -> SidebarItemInfo {
        let row = SidebarWorkspace(id: pinnedID, title: "Pinned", icon: icon, color: color)
        var info = SidebarItemInfo(workspaceRow: row, color: color)
        (info.workspace, info.workspaceRow, info.isActive) = (pinnedID, row, active)
        return info
    }

    /// A sidebar with the Pinned block holding one colored workspace and the list holding another of the same color.
    static func sidebar(color: GroupColor, icon: WorkspaceIcon?, selected: Bool) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let pinned = SidebarLayoutDocument.pinnedSection(items: [pinnedItem])
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinned.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
                .workspace(SidebarWorkspace(id: listID, title: "Listed", icon: icon, color: color)),
            ]),
        ], activeWorkspaceID: selected ? listID : nil)
        // The band draws what the model resolves (`SidebarView+Sections` reads `resolvedItemInfo`), as the app does.
        model.itemInfo = [pinnedItem.id: pinnedInfo(color: color, icon: icon, active: selected)]
        let list = SidebarListView(model: model)
        var metrics = SidebarRegionMetrics.standard
        metrics.trailingTrim = SidebarStyle.rowTrailingTrim
        list.blocks = SidebarListBlocks(sections: [pinned.id.rawValue: pinned],
                                        infos: model.resolvedItemInfo, collapsed: [],
                                        look: .quiet, metrics: metrics, drawsLines: false, appHeights: [:])
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        // The band marks its shown item as the app does (`SidebarView+Sections` sets it from the selection); one
        // sidebar has one shown workspace, so a selected case selects the pinned item and the list row both, to compare.
        if selected { list.activeTopItem = pinnedItem.id }
        list.layoutSubtreeIfNeeded()
        for view in list.rowViews.values { view.needsDisplay = true; view.layoutSubtreeIfNeeded(); view.displayIfNeeded() }
        for region in list.blockRegions {
            for view in region.itemViews.values { view.needsLayout = true; view.layoutSubtreeIfNeeded(); view.layout(); view.needsDisplay = true
                view.displayIfNeeded() }
        }
        return (list, window)
    }

    /// The glass tint a view draws: its one gradient layer's stops (nil: it draws none).
    static func glass(in view: NSView) -> [CGColor]? {
        func find(_ layer: CALayer?) -> CAGradientLayer? {
            guard let layer else { return nil }
            if let gradient = layer as? CAGradientLayer, !gradient.isHidden, (gradient.colors?.count ?? 0) > 1 { return gradient }
            return layer.sublayers?.lazy.compactMap(find).first
        }
        return find(view.layer)?.colors as? [CGColor]
    }

    static func same(_ a: [CGColor]?, _ b: [CGColor]?) -> Bool {
        guard let a, let b, a.count == b.count else { return false }
        return zip(a, b).allSatisfy { x, y in
            guard let x = x.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
                  let y = y.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
                  let p = x.components, let q = y.components, p.count == q.count else { return false }
            return zip(p, q).allSatisfy { abs($0 - $1) < 0.002 }
        }
    }

    /// Runs `body` in `appearance`'s gallery theme (Soft Blue, dark or light).
    static func themed(_ appearance: Appearance, _ body: () throws -> Void) throws {
        let input = try AANestedGroupsGalleryTests.input(appearance == .dark ? "Soft Blue" : "Soft Blue Light")
        _ = ThemeScope.app.store.apply(input)
        try body()
    }

    // MARK: Workspaces

    /// The bug: a pinned colored workspace drew no glass (a dot, or nothing with no icon), its list row the glass.
    @Test(arguments: Appearance.allCases, [false, true])
    func aPinnedWorkspaceDrawsTheGlassItsListRowDraws(_ appearance: Appearance, selected: Bool) throws {
        try Self.themed(appearance) {
            for icon in [WorkspaceIcon.swatch(.purple), nil] {
                let (list, window) = Self.sidebar(color: .purple, icon: icon, selected: selected)
                defer { window.contentView = nil; window.close() }
                let row = try HomePinnedRowAlignmentTests.row(list, Self.listID)
                let item = try HomePinnedRowAlignmentTests.item(list, Self.pinnedItem.id)
                let listed = try #require(Self.glass(in: row), "the list row draws its glass (\(appearance), selected \(selected))")
                let pinned = Self.glass(in: item)
                #expect(pinned != nil, "\(appearance), selected \(selected), icon \(String(describing: icon)): the pinned row draws no glass")
                #expect(Self.same(pinned, listed), "\(appearance), selected \(selected): the pinned row's glass is not the list row's")
                #expect(!item.showsSwatchDot, "the glass says the color: no dot beside it, as on the list row")
            }
        }
    }

    /// The one rule (`WorkspaceColorLook`) on a pinned item: the look its list row draws, no dot beside it; the dot
    /// style keeps the dot; colors off draw no color.
    @Test func aPinnedItemTakesItsListRowsColorRule() {
        for icon in [WorkspaceIcon.swatch(.red), nil, .symbol("star", tint: .blue)] {
            let info = Self.pinnedInfo(color: .red, icon: icon, active: false)
            for style in WorkspaceColorIndicatorStyle.allCases {
                let shown = info.showingColor(showsColors: true, style: style)
                var options = SidebarLayoutOptions()
                (options.showsColors, options.colorIndicator) = (true, style)
                let content = options.rowContent(SidebarWorkspace(id: Self.listID, title: "Listed", icon: icon, color: .red), machine: nil)
                #expect(shown.colorLook?.color == content.rowColor && shown.colorLook?.style == (content.rowColor == nil ? nil : content.colorStyle),
                        "\(style), icon \(String(describing: icon)): the pinned item's look is its list row's")
                if style != .dot, case .symbol? = icon { #expect(shown.color == .blue, "a symbol keeps its own tint") }
                else if style != .dot { #expect(shown.color == nil, "\(style): no dot or colored well beside the look") }
            }
            #expect(info.showingColor(showsColors: false, style: .glass).colorLook == nil)
            #expect(info.showingColor(showsColors: false, style: .glass).color == nil, "colors off: no color at all")
        }
    }

    /// A pinned workspace's tinted symbol inks in its tint, as its list row's symbol does (`SidebarIconView`); it drew
    /// in the secondary label color, so a purple star turned gray when pinned.
    @Test(arguments: Appearance.allCases)
    func aPinnedWorkspacesSymbolKeepsItsTint(_ appearance: Appearance) throws {
        try Self.themed(appearance) {
            let (list, window) = Self.sidebar(color: .purple, icon: .symbol("star.fill", tint: .purple), selected: false)
            defer { window.contentView = nil; window.close() }
            let item = try HomePinnedRowAlignmentTests.item(list, Self.pinnedItem.id)
            let ink = try #require(item.icon.contentTintColor, "the pinned symbol has an ink")
            var shown: CGColor?, want: CGColor?
            item.effectiveAppearance.performAsCurrentDrawingAppearance {
                (shown, want) = (ink.cgColor, SidebarStyle.color(.purple).cgColor)
            }
            #expect(Self.same(shown.map { [$0] }, want.map { [$0] }), "\(appearance): the pinned star draws \(String(describing: shown)), not its purple")
            #expect(item.info.symbolTint == .purple)
            let off = Self.pinnedInfo(color: .purple, icon: .symbol("star.fill", tint: .purple), active: false)
                .showingColor(showsColors: false, style: .glass)
            #expect(off.symbolTint == nil, "colors off: the symbol draws uncolored, as on the list row")
        }
    }

    /// One item view reused across looks (Pinned turned from rows into tiles): the glass moves over the new fill (a tile's
    /// well, which is opaque) and a Left Rail bar stays inside the tile's well, not on its caption (review of #76179).
    @Test func aReusedPinnedItemKeepsItsColorOverItsFillAcrossLooks() throws {
        _ = NSApplication.shared
        let view = SidebarItemRowView(frame: NSRect(x: 0, y: 0, width: 220, height: 32))
        func show(_ style: WorkspaceColorIndicatorStyle, _ look: SidebarItemRowView.Style, size: NSSize) {
            let info = Self.pinnedInfo(color: .purple, icon: nil, active: false).showingColor(showsColors: true, style: style)
            view.setFrameSize(size)
            view.configure(info, style: look)
            view.layoutSubtreeIfNeeded()
            view.layout()
            view.updateLayer()
        }
        func index(_ layer: CALayer?) -> Int? { view.layer?.sublayers?.firstIndex { $0 === layer } }
        show(.glass, .list, size: NSSize(width: 220, height: 32))
        let wash = try #require(view.colorPainter.glass, "a glass row draws its wash")
        #expect(try #require(index(wash)) == (try #require(index(view.pill))) + 1, "the row's wash lies right over its fill")
        show(.glass, .favorite, size: NSSize(width: 72, height: 72))
        #expect(try #require(index(view.colorPainter.glass)) == (try #require(index(view.chip))) + 1,
                "the tile's wash lies right over its well, not under it")
        #expect(view.colorPainter.glass?.frame == view.chip.frame)
        show(.leftRail, .favorite, size: NSSize(width: 72, height: 72))
        #expect(view.colorPainter.glass == nil, "the rail draws no wash")
        #expect(!view.colorRail.isHidden && view.chip.frame.contains(view.colorRail.frame), "the tile's bar sits inside its well")
        show(.dot, .list, size: NSSize(width: 220, height: 32))
        #expect(view.colorRail.isHidden && view.colorPainter.glass == nil, "the dot style draws neither")
    }

    // MARK: Screens and tabs (the tab bar and the screen bar)

    static func cell(tint: GroupColor, pinned: Bool, selected: Bool) -> TabCell {
        var item = TabItem(id: CmuxNextTabs.TabID(pinned ? "p" : "u"), title: "Deploy", icon: .symbol("terminal"))
        (item.tint, item.isPinned) = (tint, pinned)
        let cell = TabCell(item: item)
        cell.frame = CGRect(x: 0, y: 0, width: pinned ? 40 : 200, height: 32)
        cell.isSelected = selected
        cell.layoutLayers()
        return cell
    }

    @Test(arguments: Appearance.allCases, [false, true])
    func aPinnedTabOrScreenDrawsTheGlassAnUnpinnedOneDraws(_ appearance: Appearance, selected: Bool) throws {
        try Self.themed(appearance) {
            let pinned = Self.cell(tint: .orange, pinned: true, selected: selected)
            let unpinned = Self.cell(tint: .orange, pinned: false, selected: selected)
            let a = try #require(pinned.glassLayer, "\(appearance), selected \(selected): a pinned colored tab draws no glass")
            let b = try #require(unpinned.glassLayer)
            #expect(!a.isHidden && a.frame.width > 0, "the pinned tab's glass covers its pill")
            #expect(Self.same(a.colors as? [CGColor], b.colors as? [CGColor]), "\(appearance), selected \(selected): pinned and unpinned glass differ")
        }
    }

    /// The screen bar maps a pinned screen's color as an unpinned one's (`ScreenBarMapping.item`): the tab cell above
    /// then draws it as `aPinnedTabOrScreenDrawsTheGlassAnUnpinnedOneDraws` holds.
    @Test func aPinnedScreenKeepsItsColorInTheScreenBar() throws {
        let store = DaemonStore()
        let screens = [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1)])]),
                       ScreenSnapshot(id: 2, layout: .leaf(2), panes: [PaneSnapshot(id: 2, tabs: [TabSnapshot(surface: 2)])])]
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: screens)]))
        let workspace = try #require(store.workspaces.first)
        for (screen, pinned) in zip(workspace.screens, [true, false]) { (screen.color, screen.pinned) = ("green", pinned) }
        let items = ScreenBarMapping.shared.snapshot(workspace, untitled: { "Screen \($0)" }, emojiIcon: { _ in .none }).items
        #expect(items.count == 2)
        for item in items { #expect(item.tint == .green, "screen \(item.id) (pinned \(item.isPinned)) lost its color") }
        #expect(Set(items.map(\.isPinned)) == [true, false])
    }
}

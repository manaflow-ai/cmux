import AppKit
@testable import CmuxNextSidebar
import Testing

/// A row patch (a title, a status line, an agent's step: many a second while agents stream) builds the list's layout
/// options to read one row's content and height. The options also carried every block's height, each one a layout of
/// the block's whole region (`SidebarRegionView.layout`), which no row patch reads: Home's section and the pins were
/// laid out again on every patch batch. A row patch now measures no block; a full layout measures them as before.
@MainActor @Suite(.serialized) struct SidebarRowPatchBlockHeightsTests {
    struct Harness {
        let model: SidebarModel
        let list: SidebarListView
        let window: NSWindow
        let rows: [WorkspaceID]

        /// The block rows the list shows, by key, with their heights.
        var blockHeights: [SidebarRowKey: CGFloat] {
            var heights: [SidebarRowKey: CGFloat] = [:]
            for row in list.displayed.rows {
                if case .block = row.key { heights[row.key] = row.height }
            }
            return heights
        }
    }

    /// A list with one block above its rows (Home's section: Home and the App Store) and `count` workspace rows.
    static func make(_ count: Int = 30) -> Harness {
        _ = NSApplication.shared
        let home = LayoutItem(id: LayoutItemID("itm_bh_home"), ref: .builtIn(.home))
        let store = LayoutItem(id: LayoutItemID("itm_bh_store"), ref: .builtIn(.appStore))
        let top = LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, arrangement: .list, items: [home, store])
        let ids = (0..<count).map { WorkspaceID("bh-\($0)") }
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: top.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(machine), nodes: ids.map { SidebarNode.workspace(SidebarWorkspace(id: $0, title: $0.rawValue)) }),
        ], activeWorkspaceID: ids.first)
        let list = SidebarListView(model: model)
        var metrics = SidebarRegionMetrics.standard
        metrics.trailingTrim = SidebarStyle.rowTrailingTrim
        list.blocks = SidebarListBlocks(sections: [top.id.rawValue: top], infos: [home.id: .fallback(for: home), store.id: .fallback(for: store)],
                                        collapsed: [], look: .quiet, metrics: metrics, drawsLines: false, appHeights: [:])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 900))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        return Harness(model: model, list: list, window: window, rows: ids)
    }

    /// Five row patches, each its own batch as the feed sends them: no block's region is laid out for any of them.
    @Test func aRowPatchMeasuresNoBlock() throws {
        let h = Self.make()
        defer { h.window.close() }
        try #require(!h.blockHeights.isEmpty, "the list shows no block")
        try #require(h.list.blockMeasures >= 1, "the first layout measured no block")
        let before = h.list.blockMeasures
        for step in 0..<5 {
            var row = try #require(h.model.workspace(h.rows[step]), "bh-\(step) is not listed")
            row.title = "renamed \(step)"
            try #require(h.model.patchWorkspaces([row]), "the model refused the patch of bh-\(step)")
            #expect(h.list.workspaces[h.rows[step]]?.title == "renamed \(step)", "the patch of bh-\(step) did not reach the list")
        }
        let measured = h.list.blockMeasures - before
        #expect(measured == 0, "5 row patches laid out a block's region \(measured) times")
    }

    /// What a patched row shows is what a full layout shows for it, and the full layout still measures every block:
    /// the blocks keep their heights.
    @Test func aFullLayoutAfterPatchesMeasuresTheBlocksAndShowsTheSameRows() throws {
        let h = Self.make()
        defer { h.window.close() }
        let heights = h.blockHeights
        try #require(!heights.isEmpty, "the list shows no block")
        try #require(heights.values.allSatisfy { $0 > 0 }, "a block has no height: \(heights)")
        var row = try #require(h.model.workspace(h.rows[3]), "bh-3 is not listed")
        row.title = "renamed"
        try #require(h.model.patchWorkspaces([row]), "the model refused the patch")
        let patched = try #require(h.list.displayed.row(for: .workspace(h.rows[3])), "bh-3 has no row")
        let before = h.list.blockMeasures
        h.list.reload(animated: false)
        #expect(h.list.blockMeasures - before >= heights.count, "a full layout measured \(h.list.blockMeasures - before) blocks of \(heights.count)")
        #expect(h.blockHeights == heights, "the blocks' heights changed: \(h.blockHeights), were \(heights)")
        let laidOut = try #require(h.list.displayed.row(for: .workspace(h.rows[3])), "bh-3 has no row after the layout")
        #expect(laidOut.content == patched.content, "the patched row shows other content than a full layout gives it")
        #expect(laidOut.height == patched.height && laidOut.y == patched.y, "the patched row sits elsewhere than a full layout puts it")
    }
}

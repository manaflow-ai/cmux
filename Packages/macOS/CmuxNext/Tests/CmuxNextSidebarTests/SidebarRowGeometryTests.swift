import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// The sidebar list's passes over its realized rows read the row inset once (CMUX NEXT Stable perf gate). The inset is
/// derived from the density, the text size and the glyph size on every read, and a row's frame read it four to six
/// times. In the fleet's traces of a 400-workspace sidebar with 15 agents ticking, `realizeVisibleRows` and its prune
/// spent nearly all their time there: 213 of 242 samples across the workspace switch matrix, 68 of 77 while ticking.
@MainActor @Suite struct SidebarRowGeometryTests {
    struct Harness {
        let sidebar: SidebarView
        let window: NSWindow
        var list: SidebarListView { sidebar.list }
    }

    /// `count` workspaces: four groups of three first (headers that reach over their rails, and members), then loose
    /// rows, in a sidebar 900 pt tall.
    static func make(_ count: Int) -> Harness {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let ids = (0..<count).map { WorkspaceID("geo-\($0)") }
        let ws = { (id: WorkspaceID) in SidebarWorkspace(id: id, title: id.rawValue) }
        var nodes: [SidebarNode] = (0..<4).map { g in
            SidebarNode.group(SidebarGroup(id: GroupID("geo-g\(g)"), name: "Group \(g)", color: .green,
                                workspaces: ids[g * 3..<g * 3 + 3].map(ws)))
        }
        nodes += ids[12...].map { SidebarNode.workspace(ws($0)) }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], activeWorkspaceID: ids.first)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        return Harness(sidebar: sidebar, window: window)
    }

    @Test func aPassOverTheRealizedRowsReadsTheInsetOnce() throws {
        let h = Self.make(400)
        defer { h.window.close() }
        let realized = h.list.rowViews.count
        try #require(realized >= 20, "only \(realized) rows realized")
        let before = h.list.insetReads
        h.list.realizeVisibleRows()
        let reads = h.list.insetReads - before
        #expect(reads <= 1, "a pass over \(realized) realized rows read the row inset \(reads) times")
    }

    /// Every realized row sits at its own frame after a width change, read again for the new width, as before.
    @Test(arguments: [320.0, 200.0, 260.0])
    func aWidthChangePlacesEveryRealizedRowAtItsFrame(_ width: CGFloat) throws {
        let h = Self.make(400)
        defer { h.window.close() }
        h.window.setContentSize(NSSize(width: width, height: 900))
        h.sidebar.frame = NSRect(x: 0, y: 0, width: width, height: 900)
        h.sidebar.layoutSubtreeIfNeeded()
        let list = h.list
        try #require(!list.rowViews.isEmpty)
        var checked = 0
        for (key, view) in list.rowViews {
            guard let row = list.displayed.row(for: key), !view.isHidden else { continue }
            #expect(view.frame == list.drawnFrame(for: row), "\(key) at \(view.frame), its frame is \(list.drawnFrame(for: row))")
            checked += 1
        }
        #expect(checked >= 20, "only \(checked) rows checked at width \(width)")
    }

    /// Resizing the sidebar resizes uncolored group blocks, card blocks and their glass rims to match their headers.
    @Test func aWidthChangeResizesGroupBlocksAndGlassRims() throws {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let ws = { (id: String) in SidebarWorkspace(id: WorkspaceID(id), title: id) }
        let collapsedID = GroupID("resize-uncolored-collapsed")
        let openID = GroupID("resize-uncolored-open")
        let coloredID = GroupID("resize-colored-open")
        var collapsed = SidebarGroup(id: collapsedID, name: "App store", isCollapsed: true, workspaces: [ws("rc-0"), ws("rc-1")])
        collapsed.tint = .none
        var open = SidebarGroup(id: openID, name: "Chief models", isCollapsed: false, workspaces: [ws("ro-0"), ws("ro-1")])
        open.tint = .none
        let colored = SidebarGroup(id: coloredID, name: "Chief agents", color: .purple, isCollapsed: false, workspaces: [ws("rp-0"), ws("rp-1")])
        var model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [
            .group(collapsed), .group(open), .group(colored),
        ])], activeWorkspaceID: WorkspaceID("ro-0"))
        model.groupHeaderDetails.background = .auto
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 220, height: 600)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()

        for width in [CGFloat(360), 190, 280] {
            let readsBefore = sidebar.list.insetReads
            window.setContentSize(NSSize(width: width, height: 600))
            sidebar.frame = NSRect(x: 0, y: 0, width: width, height: 600)
            sidebar.layoutSubtreeIfNeeded()
            sidebar.displayIfNeeded()
            #expect(sidebar.list.insetReads - readsBefore <= 1, "resize to \(width) read inset \(sidebar.list.insetReads - readsBefore) times")
            for id in [collapsedID, openID] {
                let header = try #require(sidebar.list.rowViews[.group(id)] as? GroupHeaderRowView)
                let block = try #require(sidebar.list.groupLineViews.view(for: id) as? GroupLineView)
                #expect(block.isBlock, "\(id) at \(width): expected a block")
                #expect(abs(block.frame.minX - header.frame.minX) < 0.5, "\(id) at \(width): block minX \(block.frame.minX) != header \(header.frame.minX)")
                #expect(abs(block.frame.width - header.frame.width) < 0.5, "\(id) at \(width): block width \(block.frame.width) != header \(header.frame.width)")
                let stored = try #require(sidebar.list.groupLineViews.lines.first { $0.group == id })
                #expect(stored.frame == block.frame, "\(id) at \(width): stored line frame \(stored.frame) != view \(block.frame)")
                #expect(!block.rim.isHidden, "\(id) at \(width): block rim should be visible")
                #expect(block.rim.frame == block.bounds, "\(id) at \(width): block rim frame \(block.rim.frame) != \(block.bounds)")
                let blockRimWidth = block.rim.stroke.path?.boundingBoxOfPath.width ?? 0
                #expect(abs(blockRimWidth - block.bounds.width) < 2, "\(id) at \(width): block rim stroke width \(blockRimWidth) != \(block.bounds.width)")
                #expect(!header.rim.isHidden, "\(id) at \(width): header rim should be visible")
                #expect(header.rim.frame == header.bounds, "\(id) at \(width): header rim frame \(header.rim.frame) != \(header.bounds)")
                let headerRimWidth = header.rim.stroke.path?.boundingBoxOfPath.width ?? 0
                #expect(abs(headerRimWidth - header.bounds.width) < 2, "\(id) at \(width): header rim stroke width \(headerRimWidth) != \(header.bounds.width)")
            }
            let coloredHeader = try #require(sidebar.list.rowViews[.group(coloredID)] as? GroupHeaderRowView)
            #expect(!coloredHeader.rim.isHidden, "colored header at \(width): rim should be visible")
            let coloredRimWidth = coloredHeader.rim.stroke.path?.boundingBoxOfPath.width ?? 0
            #expect(abs(coloredRimWidth - coloredHeader.bounds.width) < 2, "colored header at \(width): rim stroke width \(coloredRimWidth) != \(coloredHeader.bounds.width)")
        }

        // Card style: every group (colored too) draws a block that must also track width changes.
        sidebar.model.groupHeaderDetails.background = .card
        sidebar.renderNow()
        window.setContentSize(NSSize(width: 340, height: 600))
        sidebar.frame = NSRect(x: 0, y: 0, width: 340, height: 600)
        sidebar.layoutSubtreeIfNeeded()
        let coloredHeader = try #require(sidebar.list.rowViews[.group(coloredID)] as? GroupHeaderRowView)
        let coloredCard = try #require(sidebar.list.groupLineViews.view(for: coloredID) as? GroupLineView)
        #expect(coloredCard.isBlock, "card style: colored group should draw a block")
        #expect(abs(coloredCard.frame.width - (coloredHeader.frame.width + 2 * SidebarStyle.groupRailReach)) < 0.5,
                "card style: block width \(coloredCard.frame.width) did not resize with header \(coloredHeader.frame.width)")
    }
}

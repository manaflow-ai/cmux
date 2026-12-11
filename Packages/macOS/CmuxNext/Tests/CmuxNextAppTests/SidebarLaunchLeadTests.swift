import CoreGraphics
@testable import CmuxNextSidebar
import AppKit
import CmuxNextDesign
import Foundation
import Testing

/// A relaunch draws the saved rows before the sidebar document is back. Home's `sec_top` block then arrived above
/// the first row and pushed every row down by its height (the relaunch bench: `insert block("sec_top")`, then each
/// workspace row 32 pt lower, in every window). The layout cache's lead holds its place from the first layout, so
/// the first frame is the final one (Leo, 2026-12-09: "there's also a decent amount of layout shift on the sidebar
/// when it comes back").
@MainActor @Suite struct SidebarLaunchLeadTests {
    static let machine = CmuxNextSidebar.SidebarSection(
        kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)),
        nodes: (0..<5).map { .workspace(SidebarWorkspace(id: WorkspaceID("w\($0)"), title: "w\($0)")) })
    static let top = CmuxNextSidebar.SidebarSection(
        kind: .custom(SidebarCustomSection(id: SidebarLayoutDocument.topSectionID.rawValue)), nodes: [])

    @Test func seededFirstLayoutIsTheFinalOne() throws {
        let metrics = SidebarLayoutMetrics.standard
        let id = SidebarLayoutDocument.topSectionID.rawValue
        var done = SidebarLayoutOptions()
        done.blockHeights = [id: 32]
        // The list once the document is back: sec_top's block, then the rows.
        let final = SidebarLayout.make(sections: [Self.top, Self.machine], metrics: metrics, options: done)
        let block = try #require(final.row(for: .block(id)))
        let firstRow = try #require(final.rows.first { if case .workspace = $0.key { true } else { false } })
        // Without the lead the first layout has no sec_top and its rows start higher: the shift the bench counted.
        let bare = SidebarLayout.make(sections: [Self.machine], metrics: metrics, options: SidebarLayoutOptions())
        #expect(bare.row(for: firstRow.key)?.y != firstRow.y)
        // With the saved lead the first layout (no document yet) already holds sec_top, and every row is where it ends.
        var launching = SidebarLayoutOptions()
        launching.lead = SidebarLaunchLead(blocks: [.init(id: id, y: Double(block.y), height: Double(block.height))],
                                           rowsStart: Double(firstRow.y))
        let first = SidebarLayout.make(sections: [Self.machine], metrics: metrics, options: launching)
        #expect(first.rows.first?.key == .block(id))
        #expect(first.rows.map(\.key) == final.rows.map(\.key))
        for row in final.rows {
            let seeded = try #require(first.row(for: row.key))
            #expect(seeded.y == row.y && seeded.height == row.height, "\(row.key) moves from \(seeded.y) to \(row.y)")
        }
        var shift = SidebarLaunchShift()
        func frames(_ layout: SidebarLayout) -> [(key: String, y: CGFloat, height: CGFloat)] {
            layout.rows.map { (String(describing: $0.key), $0.y, $0.height) }
        }
        shift.note(old: frames(first), new: frames(final))
        #expect(shift.movedRows == 0 && shift.insertedAbove == 0 && shift.heightChanges == 0)
    }

    /// The cache round trip: what the quit saves is what the launch holds, and the lead is spent once the blocks drew.
    @Test func theLeadIsHeldUntilTheBlocksDraw() throws {
        let id = SidebarLayoutDocument.topSectionID.rawValue
        let rows = [SidebarRow(key: .block(id), y: 0, height: 32, section: .custom(id), group: nil, siblingIndex: 0, parentIndex: nil,
                               isLastInGroup: false, isCollapsed: false, childCount: 0, groupColor: nil)]
        let saved = try #require(SidebarLaunchLead.capture(rows))
        #expect(saved == LayoutCacheSidebarLead(blocks: [.init(id: id, y: 0, height: 32)], rowsStart: 32))
        let model = SidebarModel()
        model.awaitsDocument = true
        var launch = SidebarListLaunch()
        launch.restore(scrollY: 0, lead: saved)
        var o = SidebarLayoutOptions()
        launch.setBlocks(&o, heights: [:], model: model, hasBlocks: false)
        #expect(o.lead?.blocks.first?.id == id, "the first layout holds sec_top")
        #expect(launch.lead != nil)
        launch.setBlocks(&o, heights: [id: 32], model: model, hasBlocks: true)
        #expect(o.lead == nil && launch.lead == nil, "the document's blocks took the place")
    }

    /// Layouts before the window is on screen build its first frame and count no shift; once it is, a row that moves counts.
    @Test func onlyLayoutsTheWindowShowsCount() {
        _ = NSApplication.shared
        let rows = (0..<3).map { SidebarWorkspace(id: WorkspaceID("w\($0)"), title: "w\($0)") }
        func sections(_ rows: [SidebarWorkspace]) -> [CmuxNextSidebar.SidebarSection] {
            [CmuxNextSidebar.SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: rows.map(SidebarNode.workspace))]
        }
        let model = SidebarModel(sections: sections(rows), activeWorkspaceID: nil)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.list.pointerIsOverList = { _ in false }
        sidebar.list.launch.counts = { true }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 700), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 700)
        sidebar.renderNow()
        // Not ordered in: a row added on top builds the first frame.
        model.setSections(sections([SidebarWorkspace(id: WorkspaceID("top"), title: "top")] + rows))
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        #expect(sidebar.list.launch.shift.insertedAbove == 0 && sidebar.list.launch.shift.movedRows == 0)
        window.orderFrontRegardless()
        model.setSections(sections([SidebarWorkspace(id: WorkspaceID("top2"), title: "top2")] + rows))
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        #expect(sidebar.list.launch.shift.insertedAbove + sidebar.list.launch.shift.movedRows > 0, "a shift on screen counts")
    }
}

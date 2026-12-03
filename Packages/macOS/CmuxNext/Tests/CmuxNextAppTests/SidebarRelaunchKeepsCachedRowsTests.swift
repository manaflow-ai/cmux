import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Relaunch after Restart to Update: the sidebar draws the launch snapshot's rows at once (rowState `.stale`), then the
/// daemon's live tree lists the same rows (`.live`). Leo, 2026-11-28: "it brings back the cached thing super fast. but
/// then it tears it down with a re-render of everythng ... first frame is good, second frame ruins it, then the
/// settled frame is the same as the first frame so you shouldnt have torn down dfuring second frame."
/// A stale row turning live in its place was a structural change: the list laid out every row again. It is now a
/// patch of each row in place: no reload, no row laid out, no row view made, the same row views on screen.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRelaunchKeepsCachedRowsTests {
    struct Harness {
        let sidebar: SidebarView
        let model: SidebarModel
        let window: NSWindow
        let live: [SidebarWorkspace]
    }

    static func make(_ count: Int) -> Harness {
        _ = NSApplication.shared
        let live = (0..<count).map { SidebarWorkspace(id: WorkspaceID("rk-\($0)"), title: "workspace \($0)") }
        let cached = live.map { row -> SidebarWorkspace in var row = row; row.rowState = .stale; return row }
        let model = SidebarModel(sections: sections(cached), activeWorkspaceID: WorkspaceID("rk-0"))
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.list.pointerIsOverList = { _ in false }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        window.orderFrontRegardless()
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        return Harness(sidebar: sidebar, model: model, window: window, live: live)
    }

    static func sections(_ rows: [SidebarWorkspace]) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        return [SidebarSection(kind: .machine(machine), nodes: rows.map(SidebarNode.workspace))]
    }

    @Test func liveTreeEqualToTheSnapshotRecreatesNoRowView() {
        for count in [50, 200] {
            let h = Self.make(count)
            defer { h.window.close() }
            let before = h.sidebar.list.rowViews.mapValues(ObjectIdentifier.init)
            #expect(!before.isEmpty)
            _ = SidebarPerfCounters.report(reset: true)
            h.model.setSections(Self.sections(h.live))
            h.sidebar.renderNow()
            h.sidebar.layoutSubtreeIfNeeded()
            let counts = SidebarPerfCounters.report(reset: true)
            #expect(counts["list_reloads"] ?? 0 == 0, "rows \(count): the live tree laid the list out again: \(counts)")
            #expect(counts["layout_rows"] ?? 0 == 0, "rows \(count): rows laid out: \(counts)")
            #expect(counts["row_views_made"] ?? 0 == 0, "rows \(count): row views made: \(counts)")
            #expect(h.sidebar.list.rowViews.mapValues(ObjectIdentifier.init) == before, "rows \(count): row views were re-created")
            #expect(h.model.workspace(WorkspaceID("rk-0"))?.rowState == .live)
            #expect(h.sidebar.list.workspaces[WorkspaceID("rk-0")]?.rowState == .live)
        }
    }

    /// One row's content changed between the snapshot and the live tree: only that row is patched.
    @Test func onlyTheChangedRowIsPatched() {
        let h = Self.make(50)
        defer { h.window.close() }
        let before = h.sidebar.list.rowViews.mapValues(ObjectIdentifier.init)
        var live = h.live
        live[3].title = "renamed while away"
        _ = SidebarPerfCounters.report(reset: true)
        h.model.setSections(Self.sections(live))
        h.sidebar.renderNow()
        let counts = SidebarPerfCounters.report(reset: true)
        #expect(counts["list_reloads"] ?? 0 == 0, "\(counts)")
        #expect(counts["row_patches"] == 50, "every stale row turns live in place: \(counts)")
        #expect(h.sidebar.list.rowViews.mapValues(ObjectIdentifier.init) == before)
        #expect(h.sidebar.list.workspaces[WorkspaceID("rk-3")]?.title == "renamed while away")
    }

    /// A row the live tree adds is structural still: the list lays out.
    @Test func anAddedRowStillLaysTheListOut() {
        let h = Self.make(50)
        defer { h.window.close() }
        var live = h.live
        live.insert(SidebarWorkspace(id: WorkspaceID("rk-added"), title: "added"), at: 4)
        _ = SidebarPerfCounters.report(reset: true)
        h.model.setSections(Self.sections(live))
        h.sidebar.renderNow()
        let counts = SidebarPerfCounters.report(reset: true)
        #expect(counts["list_reloads"] == 1, "\(counts)")
        #expect(h.sidebar.list.displayed.row(for: .workspace(WorkspaceID("rk-added"))) != nil)
    }
}

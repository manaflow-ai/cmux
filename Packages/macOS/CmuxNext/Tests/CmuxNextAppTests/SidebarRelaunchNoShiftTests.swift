import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A relaunch draws the sidebar from the layout cache (row heights, open folds, scroll) and the launch snapshot's
/// stale rows, which lack the live-only facts (status, progress, unread, branch, process, notification). Leo,
/// 2026-12-09: "there's also a decent amount of layout shift on the sidebar when it comes back". These check the
/// first frame equals the one saved at the quit, and the live rows' arrival moves no row and no scroll.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRelaunchNoShiftTests {
    struct Harness {
        let sidebar: SidebarView
        let model: SidebarModel
        let window: NSWindow
    }

    static let count = 120

    /// Rows as the daemon serves them: every third with a status and progress, every fifth unread, all with a folder.
    static func live() -> [SidebarWorkspace] {
        (0..<count).map { i in
            var ws = SidebarWorkspace(id: WorkspaceID("ns-\(i)"), title: "workspace \(i)")
            ws.directory = "/Users/me/src/project-\(i % 7)"
            if i % 3 == 0 { ws.status = "Running tests"; ws.progress = SidebarProgress(value: 0.4) }
            if i % 4 == 0 { ws.branch = "lane/feature-\(i)"; ws.process = "cargo" }
            if i % 5 == 0 { ws.unread = .count(3); ws.notificationText = "Finished" }
            ws.agentStep = i % 6 == 0 ? "Editing files" : nil
            return ws
        }
    }

    /// The launch snapshot's copy of `live`: title, folder and icon only (SidebarRowState.stale).
    static func stale(_ live: [SidebarWorkspace]) -> [SidebarWorkspace] {
        live.map { row in
            var row = row
            row.rowState = .stale
            (row.status, row.progress, row.branch, row.process, row.notificationText, row.agentStep) = (nil, nil, nil, nil, nil, nil)
            row.unread = .none
            return row
        }
    }

    static func sections(_ rows: [SidebarWorkspace]) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        return [SidebarSection(kind: .machine(machine), nodes: rows.map(SidebarNode.workspace))]
    }

    static func make(_ rows: [SidebarWorkspace], cached: LayoutCacheSidebar? = nil) -> Harness {
        _ = NSApplication.shared
        let model = SidebarModel(sections: sections(rows), activeWorkspaceID: WorkspaceID("ns-0"))
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.list.pointerIsOverList = { _ in false }
        sidebar.list.launch.counts = { true }
        if let cached { SidebarLaunchLayout.restore(cached, in: sidebar) }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 700), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 700)
        window.orderFrontRegardless()
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        return Harness(sidebar: sidebar, model: model, window: window)
    }

    static func frames(_ h: Harness) -> [String: CGRect] {
        Dictionary(uniqueKeysWithValues: h.sidebar.list.displayed.rows.compactMap { row -> (String, CGRect)? in
            guard case let .workspace(id) = row.key else { return nil }
            return (id.rawValue, CGRect(x: 0, y: row.y, width: 0, height: row.height))
        })
    }

    static func scrollY(_ h: Harness) -> CGFloat { h.sidebar.scrollView.contentView.bounds.minY }

    /// The sidebar at the quit, scrolled into its list: its frames, its offset and its cache entry.
    static func quit() -> (frames: [String: CGRect], scroll: CGFloat, cached: LayoutCacheSidebar) {
        let h = make(Self.live())
        defer { h.window.close() }
        let clip = h.sidebar.scrollView.contentView
        clip.setBoundsOrigin(NSPoint(x: 0, y: 900))
        h.sidebar.scrollView.reflectScrolledClipView(clip)
        h.sidebar.layoutSubtreeIfNeeded()
        return (frames(h), scrollY(h), SidebarLaunchLayout.capture(h.sidebar, width: 260, collapsed: false))
    }

    /// Live rows arrive: the stale rows turn live in place.
    static func goLive(_ h: Harness) -> SidebarLaunchShift {
        h.sidebar.list.launch.shift = SidebarLaunchShift()
        h.model.setSections(sections(live()))
        h.sidebar.renderNow()
        h.sidebar.layoutSubtreeIfNeeded()
        return h.sidebar.list.launch.shift
    }

    /// The first frame from the cache is the frame at the quit: every saved row at its place and height, same offset.
    @Test func theFirstFrameIsTheQuitFrame() {
        let saved = Self.quit()
        #expect(saved.scroll == 900)
        #expect(!saved.cached.rowHeights.isEmpty)
        let h = Self.make(Self.stale(Self.live()), cached: saved.cached)
        defer { h.window.close() }
        #expect(Self.scrollY(h) == saved.scroll)
        let now = Self.frames(h)
        let kept = saved.cached.rowHeights.map(\.id)
        let moved = kept.filter { now[$0] != saved.frames[$0] }
        #expect(moved.isEmpty, "rows not at their quit frame: \(moved.prefix(5).map { "\($0) \(String(describing: saved.frames[$0])) -> \(String(describing: now[$0]))" })")
    }

    /// The live rows' arrival moves no row and no scroll; without the cache the same arrival moved rows (the "before").
    @Test func liveRowsMoveNothing() {
        let saved = Self.quit()
        let before = Self.make(Self.stale(Self.live()))
        let beforeScroll = Self.scrollY(before)
        let without = Self.goLive(before)
        let beforeScrollChanged = Self.scrollY(before) != beforeScroll
        before.window.close()

        let h = Self.make(Self.stale(Self.live()), cached: saved.cached)
        defer { h.window.close() }
        let scroll = Self.scrollY(h)
        let with = Self.goLive(h)
        print("SIDEBAR-LAUNCH-SHIFT before=\(without.report) scroll_changed=\(beforeScrollChanged) after=\(with.report)")
        #expect(without.rowFrameChanges > 0, "the stale rows draw shorter than the live ones: the shift this fixes")
        #expect(with.rowFrameChanges == 0, "\(with.samples)")
        #expect(with.scrollChanges == 0)
        #expect(Self.scrollY(h) == scroll)
        #expect(Self.frames(h).filter { saved.frames[$0.key] != nil }.allSatisfy { saved.frames[$0.key] == $0.value })
    }

    /// A late icon, badge or second line on a live row that had none at the quit keeps the row's reserved height
    /// only while it is stale; a live row whose content truly grew takes its height (it is news, not a shift).
    @Test func reservedHeightsApplyToStaleRowsOnly() {
        var o = SidebarLayoutOptions()
        o.reservedHeights = [WorkspaceID("a"): 61]
        var stale = SidebarWorkspace(id: WorkspaceID("a"), title: "a")
        stale.rowState = .stale
        #expect(o.rowContent(stale, machine: nil).reservedHeight == 61)
        #expect(o.rowContent(SidebarWorkspace(id: WorkspaceID("a"), title: "a"), machine: nil).reservedHeight == nil)
    }

    /// Open folds survive the quit: the Done, Settled, Archived and "Show N more" lists the person had open.
    @Test func openFoldsRoundTrip() {
        let folds = [SidebarDoneFoldID(section: .machine(MachineID("m1")), group: GroupID("g"), kind: .done),
                     SidebarDoneFoldID(section: .pinned, group: nil, kind: .archived),
                     SidebarDoneFoldID(section: .custom("c"), group: nil, kind: .settled, folder: "/src")]
        for fold in folds { #expect(SidebarDoneFoldID(cacheKey: fold.cacheKey) == fold) }
        let model = SidebarModel(sections: Self.sections([]), activeWorkspaceID: nil)
        SidebarLaunchLayout.restore(model, rowHeights: [], openFolds: ["d" + folds[0].cacheKey, "s" + SidebarDoneFoldID.projects.cacheKey])
        #expect(model.openDoneFolds == [folds[0]])
        #expect(model.openShowMore == [.projects])
    }

    /// The counter names each source: a height change, a move below it, an insert above.
    @Test func theCounterNamesItsSources() {
        var shift = SidebarLaunchShift()
        shift.note(old: [("a", 0, 28), ("b", 28, 28)], new: [("p", 0, 28), ("a", 28, 46), ("b", 74, 28)])
        #expect(shift.insertedAbove == 1)
        #expect(shift.heightChanges == 1)
        #expect(shift.movedRows == 1)
        shift.noteScroll(from: 10, to: 10.2)
        #expect(shift.scrollChanges == 0)
    }
}

import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// "Will we be able to do this without showing incorrect / stale UI in the sidebar?" (Aziz, on bounding the row
/// feed's flush by what the list draws). After a write that every row reads, a sidebar of 2,000 workspaces maps the
/// rows the list draws and one slice of the others per frame, so for some frames most rows are older than their
/// stores. These tests run a real list over a real feed (``SidebarRowWindowFixture``) and check what the person sees:
///
/// 1. the frame's maps are the same at 200 and at 2,000 rows;
/// 2. no row view is ever given a row that waits: one that comes into view by a scroller jump, a reveal, a keyboard
///    walk or a reload is mapped first;
/// 3. a group header's unread total counts members that have no row, and what the model reads from rows out of view
///    (the Recents needs-you rule) is right within a stated number of frames, at once when few rows changed;
/// 4. once writes stop, every row is current within `ceil((rows - window) / budget)` frames, each mapped once.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRowWindowDrawTests {
    typealias Fixture = SidebarRowWindowFixture
    static let budget = SidebarRowFeed.flushRowBudget

    // MARK: 1. The bound

    @Test func theFrameAfterAWriteEveryRowReadsMapsTheSameAt200AndAt2000Rows() throws {
        var firsts: [Int] = []
        for rows in [200, 2_000] {
            let fixture = try Fixture(rows: rows)
            defer { fixture.window.close() }
            let window = fixture.windowRows
            try #require(window.count >= 15 && window.count <= 120, "the list draws \(window.count) rows")
            #expect(fixture.drawn.isSubset(of: window) && window.count - fixture.drawn.count <= 2, "the feed's window (\(window.count) rows) is not the \(fixture.drawn.count) rows the list has views for")
            fixture.shared.theme = 1
            let first = fixture.frame()
            #expect(first == window.count + Self.budget, "\(rows) rows: the frame mapped \(first), not the \(window.count) drawn and a slice of \(Self.budget)")
            #expect(fixture.staleViews().isEmpty, "\(rows) rows: drawn stale after the frame: \(fixture.staleViews())")
            print("SIDEBAR-WINDOW-BOUND list rows=\(rows) window=\(window.count) first_frame_maps=\(first)")
            firsts.append(first)
        }
        #expect(firsts[0] == firsts[1], "the frame's maps grew with the sidebar: \(firsts)")
    }

    // MARK: 2. No stale draw

    @Test func aScrollerJumpAcrossAThousandRowsDrawsNoStaleRow() throws {
        let fixture = try Fixture(rows: 2_000)
        defer { fixture.window.close() }
        fixture.shared.theme = 1
        fixture.frame()
        // A row far out of view that the first frame left waiting changes again: it hears nothing more.
        let far = try #require(fixture.ids[1_200...].first { fixture.feed.waits($0) }, "no row out of view waits: the jump proves nothing")
        fixture.cells[far]?.title = "renamed out of view"
        let mapped = fixture.maps
        try fixture.scroll(to: far)
        #expect(fixture.staleViews().isEmpty, "the jump drew: \(fixture.staleViews())")
        let shown = try #require((fixture.list.rowViews[.workspace(far)] as? WorkspaceRowView)?.lastConfiguration?.0)
        #expect(shown.title == "renamed out of view theme 1")
        #expect(fixture.maps - mapped <= fixture.drawn.count + 2, "the jump mapped \(fixture.maps - mapped) rows for \(fixture.drawn.count) drawn")
        #expect(fixture.feed.isBehind, "the jump mapped every row, not the ones it drew")
        // And back, to rows the first frame left waiting above the window it mapped.
        try fixture.scroll(to: try #require(fixture.ids[400...].first { fixture.feed.waits($0) }))
        #expect(fixture.staleViews().isEmpty, "the jump back drew: \(fixture.staleViews())")
    }

    @Test func revealInSidebarOfARowThatWaitsDrawsItCurrent() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let fixture = try Fixture(rows: 2_000)
        defer { fixture.window.close() }
        fixture.shared.theme = 1
        fixture.frame()
        let far = try #require(fixture.ids[1_500...].first { fixture.feed.waits($0) }, "no row out of view waits")
        #expect(fixture.sidebar.revealWorkspace(far))
        let shown = try #require((fixture.list.rowViews[.workspace(far)] as? WorkspaceRowView)?.lastConfiguration?.0, "the revealed row has no view")
        #expect(shown.title == fixture.title(far))
        #expect(fixture.staleViews().isEmpty, "the reveal drew: \(fixture.staleViews())")
    }

    @Test func aKeyboardWalkPastTheWindowDrawsNoStaleRow() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let fixture = try Fixture(rows: 2_000)
        defer { fixture.window.close() }
        let model = fixture.model, list = fixture.list
        model.activeWorkspaceID = fixture.ids[0]
        list.reload(animated: false)
        fixture.shared.theme = 1
        fixture.frame()
        // The selection moves down one row at a time, as the Down arrow moves it, past the rows the first frame mapped.
        for step in 1...150 {
            let old = model.selectedItem, oldSelection = model.selection
            model.activeWorkspaceID = fixture.ids[step]
            if !list.patchSelection(from: old, oldSelection: oldSelection) { list.reload(animated: false) }
            let stale = fixture.staleViews()
            #expect(stale.isEmpty, "step \(step) drew: \(stale)")
            if !stale.isEmpty { break }
        }
        #expect(fixture.drawn.contains(fixture.ids[150]), "the walk did not bring its row into view")
        #expect(fixture.feed.isBehind)
    }

    /// Rows above close while rows wait: the reload brings rows into view that the first frame did not map.
    @Test func aReloadThatBringsWaitingRowsIntoViewDrawsThemCurrent() throws {
        let fixture = try Fixture(rows: 2_000)
        defer { fixture.window.close() }
        fixture.shared.theme = 1
        fixture.frame()
        fixture.ids.removeFirst(700)
        fixture.pass()
        #expect(!fixture.drawn.isEmpty)
        #expect(fixture.staleViews().isEmpty, "the reload drew: \(fixture.staleViews())")
    }

    // MARK: 3. Cross-row readers

    /// A folded group's members have no row; its header draws their unread total. Stated bound: the members of a
    /// header in view go first in each frame's slice, so the total is right in the next frame when up to a slice of
    /// rows changed, and within `ceil(members / budget)` frames after a write every row reads. No frame maps more
    /// than the rows drawn and one slice, whatever the group holds.
    @Test func aFoldedGroupsUnreadTotalIsRightWithinTheStatedFramesAndNoFrameGrowsWithTheGroup() throws {
        let members = 400, fixture = try Fixture(rows: 2_000, group: 5..<5 + members) { $0.groupHeaderDetails.unreadCount = true }
        defer { fixture.window.close() }
        #expect(try fixture.headerUnread() == UnreadState.none)
        // Few rows changed: the next frame.
        fixture.cells[fixture.ids[20]]?.unread = 2
        #expect(fixture.settle() == [1])
        #expect(try fixture.headerUnread() == .count(2))
        // Every row changed, two members' unread among them.
        let window = fixture.windowRows.count
        fixture.shared.theme = 1
        fixture.cells[fixture.ids[300]]?.unread = 7
        fixture.cells[fixture.ids[404]]?.unread = 1
        var frames = 0
        while try fixture.headerUnread() != .count(10), frames < 1_000 {
            let mapped = fixture.frame()
            frames += 1
            #expect(mapped <= window + Self.budget, "frame \(frames) mapped \(mapped) rows for \(window) drawn: it grew with the group")
            #expect(fixture.staleViews().isEmpty)
        }
        let bound = (members + Self.budget - 1) / Self.budget
        #expect(frames <= bound, "the folded header's total was right after \(frames) frames; the bound is \(bound)")
        #expect(fixture.feed.isBehind, "the total waited for every row of the sidebar")
        print("SIDEBAR-WINDOW-BOUND folded group members=\(members) frames=\(frames) bound=\(bound)")
    }

    /// The header is out of view when its members change, then scrolls in: the same bound from the frame it shows.
    @Test func aFoldedGroupScrolledIntoViewHasItsMembersTotalWithinTheStatedFrames() throws {
        let members = 400, fixture = try Fixture(rows: 2_000, group: 1_000..<1_000 + members) { $0.groupHeaderDetails.unreadCount = true }
        defer { fixture.window.close() }
        fixture.shared.theme = 1
        fixture.frame()
        let late = Array(fixture.ids[1_000..<1_400].filter { fixture.feed.waits($0) }.suffix(2))
        try #require(late.count == 2, "the members did not wait")
        fixture.cells[late[0]]?.unread = 3
        fixture.cells[late[1]]?.unread = 4
        try fixture.scroll(to: fixture.ids[990])
        var frames = 0
        while try fixture.headerUnread() != .count(7), frames < 1_000 {
            fixture.frame()
            frames += 1
        }
        #expect(frames <= (members + Self.budget - 1) / Self.budget, "the header's total was right \(frames) frames after it scrolled in")
        #expect(fixture.staleViews().isEmpty)
        #expect(fixture.feed.isBehind)
    }

    /// Projects and Recents keeps a row that needs the person out of "Show more" (`SidebarLayout+Recents`); the model
    /// reads that from the row, in view or not. Stated bound: a row out of view is current, and the rows it moves
    /// are laid out again, in the next frame when no more rows changed than a flush maps, and within
    /// `ceil(rows / budget)` frames after a write every row reads.
    @Test func aNeedsYouFlipOutOfViewReachesTheModelWithinTheStatedFrames() throws {
        let fixture = try Fixture(rows: 2_000) { $0.grouping.by = .recents }
        defer { fixture.window.close() }
        let quiet = fixture.ids[1_700]
        // Few rows changed: the next frame.
        var structure = fixture.model.structureRevision
        fixture.cells[quiet]?.needsYou = true
        #expect(fixture.settle() == [1])
        #expect(fixture.model.workspace(quiet)?.agentChip == .needsYou)
        #expect(fixture.model.structureRevision != structure, "the flip did not lay the rows out again")
        // Every row changed: within the bound.
        structure = fixture.model.structureRevision
        fixture.shared.theme = 1
        fixture.frame()
        let stormed = try #require(fixture.waiting.last, "no row waits")
        fixture.cells[stormed]?.needsYou = true
        var frames = 1
        while fixture.model.workspace(stormed)?.agentChip != .needsYou, frames < 1_000 {
            fixture.frame()
            frames += 1
        }
        let bound = (2_000 + Self.budget - 1) / Self.budget
        #expect(frames >= 1 && frames <= bound, "the flip reached the model after \(frames) frames; the bound is \(bound)")
        #expect(fixture.model.structureRevision != structure)
        print("SIDEBAR-WINDOW-BOUND needs-you out of view: frames=\(frames) bound=\(bound)")
    }

    /// The Priority view's count and its bell's dot are the panel's own entries (the app ranks them from the agent
    /// lanes, `SidebarPriorityFeed`), never the sidebar rows: they do not wait with the rows.
    @Test func thePriorityCountDoesNotWaitWithTheRows() throws {
        let fixture = try Fixture(rows: 2_000)
        defer { fixture.window.close() }
        fixture.shared.theme = 1
        fixture.frame()
        let far = try #require(fixture.waiting.last, "no row waits")
        fixture.cells[far]?.needsYou = true
        #expect(fixture.model.workspace(far)?.agentChip == nil, "the row is current: the test proves nothing")
        fixture.sidebar.showPriority(SidebarPriorityPanel(entries: [SidebarPriorityEntry(id: far.rawValue, title: "asks", state: .needsYou)], shown: false))
        #expect(fixture.sidebar.priority?.attentionCount == 1)
        #expect(fixture.sidebar.priority?.bellDot == true)
    }

    // MARK: 4. Convergence

    @Test func afterWritesStopEveryRowIsCurrentWithinTheStatedFramesEachMappedOnce() throws {
        let rows = 2_000, fixture = try Fixture(rows: rows)
        defer { fixture.window.close() }
        let window = fixture.windowRows.count, before = fixture.maps
        for theme in 1...5 { fixture.shared.theme = theme } // five writes before the frame: one map a row
        let perFrame = fixture.settle()
        #expect(perFrame.count == (rows - window + Self.budget - 1) / Self.budget, "\(rows) rows took \(perFrame.count) frames")
        #expect(perFrame.dropFirst().allSatisfy { $0 <= Self.budget })
        #expect(fixture.maps - before == rows, "\(fixture.maps - before) maps for \(rows) rows")
        #expect(fixture.model.allWorkspaces.allSatisfy { $0.title == fixture.title($0.id) }, "a row of the model is not current")
        #expect(fixture.staleViews().isEmpty)
        #expect(!fixture.feed.isBehind)
        print("SIDEBAR-WINDOW-BOUND convergence rows=\(rows) window=\(window) frames=\(perFrame.count) maps=\(fixture.maps - before)")
        // One live observation a row: the next write maps each row once more.
        fixture.shared.theme = 6
        _ = fixture.settle()
        #expect(fixture.maps - before == 2 * rows)
    }
}

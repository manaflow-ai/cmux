import CmuxNextSidebar
import Testing

/// A sidebar of 850 to 1,449 workspaces spent a quarter of the main thread mapping rows again: one write that every
/// row's mapping reads marks every row dirty, and the list draws 30 to 60 of them. `SidebarRowFeedFlushBudgetTests`
/// holds a flush to ``SidebarRowFeed/flushRowBudget`` rows, oldest change first; with that alone a row in view waits
/// its turn behind up to every other row (32 frames at 2,000 rows). The feed takes a window (the rows the list
/// draws): a flush maps the window's dirty rows first and one slice of the others, so the frame's cost is the same at
/// 200 and at 2,000 rows and no row in view waits. These tests count maps per frame on that suite's fixture; nothing
/// is timed.
@MainActor @Suite struct SidebarRowFeedWindowTests {
    typealias Fixture = SidebarRowFeedFlushBudgetTests.Fixture
    /// The rows a list draws (visible plus overscan).
    static let drawn = 60

    /// The rows the feed's window names; a test moves it as a scroll does.
    final class Window { var ids: [WorkspaceID] = [] }

    /// A feed over `rows` rows whose list draws `Self.drawn` of them from row `start`, every row mapped once.
    static func fixture(rows: Int, from start: Int = 100) -> (Fixture, Window) {
        let fixture = Fixture(rows: rows), window = Window()
        window.ids = Array(fixture.ids[start..<start + drawn])
        fixture.feed.window = { (window.ids, []) }
        fixture.show()
        _ = fixture.settle()
        return (fixture, window)
    }

    static func shows(_ fixture: Fixture, _ ids: [WorkspaceID], theme: Int) -> Bool {
        ids.allSatisfy { fixture.patched[$0]?.title.hasSuffix("theme \(theme)") == true }
    }

    /// The bound: the frame after one write every row reads maps the window and one slice, at 200 rows and at 2,000.
    @Test(arguments: [200, 2_000]) func aChangeEveryRowReadsMapsTheWindowAndOneSliceInTheNextFrame(rows: Int) {
        let (fixture, window) = Self.fixture(rows: rows), budget = SidebarRowFeed.flushRowBudget
        let before = fixture.maps
        fixture.shared.theme = 1
        let first = fixture.frame()
        #expect(first == Self.drawn + budget, "\(rows) rows: the first frame mapped \(first) rows, not the window's \(Self.drawn) and a slice of \(budget)")
        #expect(Self.shows(fixture, window.ids, theme: 1), "a row in the window waited behind rows nobody sees")
        #expect(fixture.feed.isBehind)
        // Convergence: the other rows map in slices, each once, in ceil((rows - window) / budget) frames in all.
        let rest = fixture.settle()
        #expect(rest.allSatisfy { $0 <= budget }, "a later frame mapped \(rest.max() ?? 0) rows")
        #expect(1 + rest.count == (rows - Self.drawn + budget - 1) / budget, "\(rows) rows took \(1 + rest.count) frames")
        #expect(fixture.maps - before == rows, "\(fixture.maps - before) maps for one change of \(rows) rows")
        #expect(Self.shows(fixture, fixture.ids, theme: 1), "a row never showed the change")
        #expect(!fixture.feed.isBehind)
        print("SIDEBAR-WINDOW-BOUND feed rows=\(rows) window=\(Self.drawn) first_frame_maps=\(first) frames=\(1 + rest.count) maps=\(fixture.maps - before)")
        // Each row has one live observation again: the next change maps each row once more, no row twice.
        fixture.shared.theme = 2
        _ = fixture.settle()
        #expect(fixture.maps - before == 2 * rows)
        #expect(Self.shows(fixture, fixture.ids, theme: 2))
    }

    /// Writes that never stop: every frame keeps the bound and shows the window's rows as of that frame.
    @Test func underWritesThatNeverStopEveryFrameMapsTheWindowAndOneSlice() {
        let (fixture, window) = Self.fixture(rows: 2_000), budget = SidebarRowFeed.flushRowBudget
        for theme in 1...40 {
            fixture.shared.theme = theme
            let mapped = fixture.frame()
            #expect(mapped <= Self.drawn + budget, "frame \(theme) mapped \(mapped) rows")
            #expect(Self.shows(fixture, window.ids, theme: theme), "frame \(theme): a row in the window shows an older write")
        }
        _ = fixture.settle()
        #expect(Self.shows(fixture, fixture.ids, theme: 40), "after the writes stopped a row kept an older write")
    }

    /// A row dirtied five times while it waits maps once, with its last content.
    @Test func aRowChangedFiveTimesWhileItWaitsMapsOnce() {
        let (fixture, _) = Self.fixture(rows: 2_000), budget = SidebarRowFeed.flushRowBudget
        let before = fixture.maps
        fixture.shared.theme = 1
        #expect(fixture.frame() == Self.drawn + budget)
        let waiting = fixture.ids.filter { fixture.feed.waits($0) }
        #expect(waiting.count == 2_000 - Self.drawn - budget)
        for tick in 1...5 { for id in waiting { fixture.cells[id]?.title = "tick \(tick)" } }
        _ = fixture.settle()
        #expect(fixture.maps - before == 2_000, "\(fixture.maps - before) maps: a row that waited mapped more than once")
        #expect(waiting.allSatisfy { fixture.patched[$0]?.title == "tick 5 theme 1" })
    }

    /// The list asks for a row before it draws it: a waiting row maps then, once, and is not mapped again in its turn.
    @Test func aRowAskedForWhileItWaitsMapsNowAndNotAgain() {
        let (fixture, window) = Self.fixture(rows: 2_000)
        let before = fixture.maps
        fixture.shared.theme = 1
        fixture.frame()
        let asked = Array(fixture.ids.filter { fixture.feed.waits($0) }.suffix(40))
        #expect(asked.count == 40 && !Self.shows(fixture, asked, theme: 1))
        let mapped = fixture.maps
        fixture.feed.mapNow(asked + window.ids) // the window's rows are current already: they cost a lookup each
        #expect(fixture.maps - mapped == 40, "asking for 40 waiting rows mapped \(fixture.maps - mapped)")
        #expect(Self.shows(fixture, asked, theme: 1), "an asked row was not mapped before the list draws it")
        #expect(!asked.contains { fixture.feed.waits($0) })
        _ = fixture.settle()
        #expect(fixture.maps - before == 2_000, "\(fixture.maps - before) maps: an asked row mapped again in its turn")
    }

    /// A scroll moves the window: the next frame maps the rows now in it, whatever their place in the queue.
    @Test func theNextFrameMapsTheRowsAScrollBroughtIntoTheWindow() {
        let (fixture, window) = Self.fixture(rows: 2_000), budget = SidebarRowFeed.flushRowBudget
        fixture.shared.theme = 1
        fixture.frame()
        window.ids = Array(fixture.ids[1_200..<1_200 + Self.drawn]) // the scroller jumps across 1,100 rows
        let waiting = window.ids.filter { fixture.feed.waits($0) }.count
        #expect(waiting > 0)
        #expect(fixture.frame() == waiting + budget)
        #expect(Self.shows(fixture, window.ids, theme: 1))
    }

    /// The common frame: fewer rows changed than a flush maps. Nothing waits and nothing is asked for; every changed
    /// row maps in the next frame, in the window or not, as before the feed had a window.
    @Test func aChangeOfAFewRowsMapsThemAllInTheNextFrame() {
        let (fixture, _) = Self.fixture(rows: 2_000)
        let changed = Array(fixture.ids[1_500..<1_530])
        for id in changed { fixture.cells[id]?.title = "ticked" }
        #expect(!changed.contains { fixture.feed.waits($0) })
        let mapped = fixture.maps
        fixture.feed.mapNow(changed) // not behind: the frame's flush maps them
        #expect(fixture.maps == mapped)
        #expect(fixture.settle() == [30])
        #expect(changed.allSatisfy { fixture.patched[$0]?.title == "ticked theme 0" })
        #expect(!fixture.feed.isBehind)
    }
}

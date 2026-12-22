import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// The Metal list holds the rows near the visible ones (`SidebarMetalWindow`), not every row of the layout: a change
/// to a long list costs the rows near the screen, as today's realized views do. Every frame still shows every visible
/// row at the y the layout gives it, and a scroll far off holds the rows there before the frame draws.
///
/// Regression: the snapshot held all 5,000 rows and every group's line, rebuilt on every drag frame (main thread 17.8
/// ms per frame at p95, today's views 1.7 ms; the list bench's n5000 drag on cmux23). Then the list's own (hidden)
/// lines were still made for every row, twice a drag frame (`lineWindow`).
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalWindowTests {
    typealias Run = SidebarMetalDragParityTests.Run

    init() { Motion.reduceMotionOverride = true }

    @Test func aLongListHoldsOnlyTheRowsNearTheVisibleOnes() throws {
        let run = Run(metal: true, height: 520, nodes: Run.fixture(loose: 2_000))
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        try expectHeld(run, metal, "at the top")

        let middle = try run.row(.workspace(WorkspaceID("w1000")))
        run.scroll(toY: middle.y)
        try expectHeld(run, metal, "in the middle")
        #expect(metal.counters.windowMoves > 0, "a scroll a thousand rows down did not move the held rows")

        // A drag's look in the middle of the list: the held rows follow the layout, near the visible ones.
        let below = try run.row(.workspace(WorkspaceID("w1003")))
        try run.drag(.workspace(WorkspaceID("w1001"))) { card in below.y + below.height / 2 + 1 - card.maxY }
        try expectHeld(run, metal, "mid-drag")
        // The list's own lines (hidden under Metal) are made for the rows near the visible ones, not for every row.
        let cover = try #require(run.list.lineCover, "mid-drag: the drag look made the list's lines for every row")
        #expect(cover.intersects(run.scroll.contentView.bounds) && cover.height < run.list.displayed.totalHeight / 4,
                "mid-drag: the list's lines were made for \(cover), the list is \(run.list.displayed.totalHeight) tall")
        run.drop()

        let end = try #require(run.list.displayed.rows.last)
        run.scroll(toY: end.y)
        try expectHeld(run, metal, "at the end")
    }

    /// A live row (one its own view draws while it spins) stays live only while the Metal list holds it: a fling that
    /// passed every spinning row of a long list leaves the live rows near the screen, not all it passed.
    ///
    /// Regression: the live rows were dropped only when they left the layout, so an n5000 fling over the list gathered
    /// every spinning row it passed, and each flush looked through all of them several times (`keptKeys`): flushes
    /// 0.16 to 5.9 ms each, main thread p95 old 7.2, Metal 31.6 ms (r17 on cmux19).
    @Test func liveRowsAFlingLeavesBehindAreDropped() throws {
        let run = Run(metal: true, height: 520, nodes: Run.fixture(loose: 2_000))
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        let all = run.list.displayed.rows.map(\.key).filter { if case .workspace = $0 { true } else { false } }
        // What a fling over the whole list leaves when every row spins.
        metal.liveRows = Set(all)

        let middle = try run.row(.workspace(WorkspaceID("w1000")))
        run.scroll(toY: middle.y)
        metal.flush()
        #expect(metal.counters.windowMoves > 0, "a scroll a thousand rows down did not move the held rows")

        let layout = run.list.displayed
        let outside = metal.liveRows.filter { layout.position(of: $0).map { !metal.held.rows.contains($0) } ?? true }
        #expect(outside.isEmpty, "\(outside.count) live rows past the held ones (\(metal.held.rows)) are still live")
        #expect(metal.liveRows.count <= metal.held.rows.count,
                "\(metal.liveRows.count) live rows, the Metal list holds \(metal.held.rows.count)")
        #expect(metal.liveEnds.keys.allSatisfy { metal.held.rows.contains(layout.position(of: $0) ?? -1) },
                "a dropped live row still has an end time")
        // The rows kept with a view are the ones near the screen, not every live row the list ever had.
        let kept = metal.keptKeys(run.list)
        #expect(kept.count < 40, "\(kept.count) rows keep a view mid-list")
    }

    /// The Metal list holds the layout's rows near the visible ones, at their own y, and draws every visible row.
    private func expectHeld(_ run: Run, _ metal: SidebarMetalList, _ moment: String) throws {
        let ids = try #require(run.metalRows())
        let layout = run.list.displayed
        #expect(ids == run.heldRows, "\(moment): the Metal rows are not the layout's rows near the visible ones")
        #expect(run.heldCoversClip, "\(moment): the visible rows are not among the held ones")
        #expect(ids.count < 400, "\(moment): the Metal list holds \(ids.count) of \(layout.rows.count) rows")
        #expect(abs(metal.view.engine.contentInsetTop - Double(metal.held.top)) < 0.01, "\(moment): the top inset is not the held rows' top")
        #expect(abs(metal.view.engine.contentHeight - Double(layout.totalHeight)) < 1, "\(moment): the Metal list's height is not the list's")
        _ = metal.view.surface.renderImage()
        let frame = metal.view.engine.lastFrame
        #expect(frame.blankRows == 0, "\(moment): \(frame.blankRows) visible rows drew nothing")
        let clip = run.scroll.contentView.bounds
        let yByID = Dictionary(layout.rows.map { (SidebarMetalRow.id($0.key), $0.y) }, uniquingKeysWith: { first, _ in first })
        for placed in frame.rows where placed.index != nil {
            guard let y = yByID[placed.id] else {
                Issue.record("\(moment): the Metal list drew \(placed.id), which the layout does not hold")
                continue
            }
            // The engine places rows in the viewport: the row's layout y less the clip's offset.
            let laidOut = Double(y - clip.minY)
            #expect(abs(Double(placed.origin.y) - laidOut) < 1, "\(moment): \(placed.id) drawn at \(placed.origin.y), laid out at \(laidOut)")
        }
        print("METALWINDOW \(moment) held=\(metal.held.rows) of=\(layout.rows.count) top=\(metal.held.top) bottom=\(metal.held.bottom) clip=\(clip) moves=\(metal.counters.windowMoves) placed=\(frame.rows.count)")
    }
}

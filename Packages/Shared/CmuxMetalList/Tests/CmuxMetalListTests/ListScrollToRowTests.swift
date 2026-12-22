@testable import CmuxMetalListCore
import Foundation
import Testing

/// The iPhone list's content insets are its bars. A row scrolled to `.top` sat behind the navigation bar and one
/// scrolled to `.bottom` behind the tab bar (the close popover at accessibility sizes pointed at a hidden row, a
/// fold's first row opened out of sight); UIKit's positions keep the row in the part the bars leave clear.
@Suite struct ListScrollToRowTests {
    @MainActor private func engine() -> (ListLayoutEngine, [String]) {
        let engine = makeEngine(ListFixture.make(count: 500))
        engine.contentInsetTop = 100
        engine.contentInsetBottom = 80
        let rows = ListFixture.make(count: 500).snapshot().sections.flatMap { $0.isCollapsed ? [] : $0.rows.map(\.id) }
        return (engine, rows)
    }

    /// Where `id` is drawn after scrolling to it: its top and bottom in the viewport.
    @MainActor private func drawn(_ engine: ListLayoutEngine, _ id: String, _ position: ListLayoutEngine.ScrollPosition)
        throws -> (top: Double, bottom: Double) {
        #expect(engine.scrollToRow(id, position: position, animated: false))
        let frame = engine.frame(at: 1)
        let row = try #require(frame.rows.first { $0.id == id && $0.index != nil })
        return (Double(row.origin.y), Double(row.origin.y + row.display.height))
    }

    @MainActor @Test func aRowAtTheTopSitsUnderTheTopInset() throws {
        let (engine, ids) = engine()
        let row = try drawn(engine, ids[200], .top)
        #expect(abs(row.top - 100) < 0.5)
    }

    @MainActor @Test func aRowAtTheBottomSitsOverTheBottomInset() throws {
        let (engine, ids) = engine()
        let row = try drawn(engine, ids[200], .bottom)
        #expect(abs(row.bottom - (600 - 80)) < 0.5)
    }

    @MainActor @Test func theFirstItemAtTheTopIsTheListAtRest() throws {
        let (engine, ids) = engine()
        _ = try drawn(engine, ids[200], .top)
        // The list's first item (its first section's header), not the first row under it.
        let first = try #require(ListFixture.make(count: 500).snapshot().flattened().first?.row.id)
        let row = try drawn(engine, first, .top)
        #expect(engine.offset == 0)
        #expect(abs(row.top - 100) < 0.5)
    }

    @MainActor @Test func aRowBehindTheTopBarComesOutNearestUnderIt() throws {
        let (engine, ids) = engine()
        _ = try drawn(engine, ids[200], .top)
        // The row just above is behind the bar now: the nearest place shows it right under the bar.
        let row = try drawn(engine, ids[199], .nearest)
        #expect(abs(row.top - 100) < 0.5)
    }
}

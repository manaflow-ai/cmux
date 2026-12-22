@testable import CmuxMetalListCore
import Foundation
import Testing

/// `indices(above:below:)` names the rows a host must have ready: every row the frame draws, and the room asked for
/// beyond it, wherever the list is scrolled (the iPhone Workspaces list converts its rows there, ahead of the screen).
@Suite struct ListIndicesTests {
    @MainActor private func drawnIndices(_ engine: ListLayoutEngine) -> Set<Int> {
        Set(engine.frame(at: 1).rows.compactMap(\.index))
    }

    @MainActor @Test func theRowsNamedHoldEveryRowDrawn() {
        let engine = makeEngine(ListFixture.make(count: 500))
        engine.contentInsetTop = 100
        engine.contentInsetBottom = 80
        for offset in [0.0, 333, 4_000, 12_345] {
            engine.setOffset(offset)
            // The frame draws `overscan` (half a 600 pt screen) above and below.
            let near = engine.indices(above: 300, below: 300)
            let drawn = drawnIndices(engine)
            #expect(!drawn.isEmpty)
            #expect(drawn.allSatisfy { near.contains($0) }, "offset \(offset): drawn \(drawn.sorted()), named \(near)")
            let ahead = engine.indices(above: 600, below: 1_200)
            #expect(ahead.lowerBound <= near.lowerBound && ahead.upperBound >= near.upperBound)
            #expect(ahead.count > near.count)
        }
    }

    @MainActor @Test func anEmptyListNamesNothing() {
        // A fixture of no workspaces still has its section titles: an engine given no rows at all.
        let engine = ListLayoutEngine(presenter: ListFixturePresenter(), motion: .none)
        engine.setViewport(width: 320, height: 600, scale: 2)
        #expect(engine.items.isEmpty)
        #expect(engine.indices(above: 100, below: 100).isEmpty)
    }
}

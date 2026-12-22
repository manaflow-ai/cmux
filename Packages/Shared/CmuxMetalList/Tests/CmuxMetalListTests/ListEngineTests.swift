@testable import CmuxMetalListCore
import CoreGraphics
import Foundation
import Testing

/// An engine on a fixture, laid out on this thread only (no background queue), without motion unless asked.
@MainActor
func makeEngine(_ fixture: ListFixture, motion: ListMotion = .none, height: Double = 600) -> ListLayoutEngine {
    let engine = ListLayoutEngine(presenter: ListFixturePresenter(), motion: motion)
    engine.backgroundLayout = false
    engine.setViewport(width: 260, height: height, scale: 2)
    engine.apply(fixture.snapshot(), animated: false)
    return engine
}

@Suite struct ListEngineTests {
    @MainActor @Test func visibleWorkIsTheSameAtFiftyAndFiveThousandRows() {
        var visited: [Int] = []
        var laidOut: [Int] = []
        for size in [50, 5_000] {
            let engine = makeEngine(ListFixture.make(count: size))
            let first = engine.frame(at: 1)
            #expect(first.blankRows == 0)
            #expect(!first.rows.isEmpty)
            // Only the viewport and its overscan were laid out, not the list.
            #expect(engine.counters.rowsLaidOut < 40)
            visited.append(first.visitedRows)
            laidOut.append(engine.counters.rowsLaidOut)
            // Scrolling a screen lays out about a screen of new rows, at any length.
            if size == 5_000 {
                let before = engine.counters.rowsLaidOut
                engine.scroll(by: 600, phase: .wheel)
                let next = engine.frame(at: 2)
                #expect(next.blankRows == 0)
                #expect(engine.counters.rowsLaidOut - before < 30)
                // The middle of a 5,000-row list costs what a screen down from its top does (the top itself
                // visits fewer rows: it has no overscan above it).
                engine.scroll(by: engine.contentHeight / 2, phase: .wheel)
                let middle = engine.frame(at: 3)
                #expect(middle.blankRows == 0)
                #expect(abs(middle.visitedRows - next.visitedRows) <= 6)
                #expect(engine.counters.blankFrames == 0)
            }
        }
        #expect(abs(visited[0] - visited[1]) <= 4)
        #expect(abs(laidOut[0] - laidOut[1]) <= 4)
    }

    @MainActor @Test func everyDrawnRowCoversTheViewportWithoutGaps() {
        let engine = makeEngine(ListFixture.make(count: 500))
        for step in 0..<20 {
            engine.scroll(by: 173, phase: .wheel)
            let frame = engine.frame(at: Double(step + 1))
            #expect(frame.blankRows == 0)
            let rows = frame.rows.filter { $0.index != nil }.sorted { $0.origin.y < $1.origin.y }
            guard let first = rows.first, let last = rows.last else { Issue.record("no rows"); return }
            #expect(first.origin.y <= 0.001)
            #expect(last.frame.maxY >= CGFloat(min(600, frame.contentHeight - frame.offset)) - 0.001)
            for (a, b) in zip(rows, rows.dropFirst()) { #expect(abs(a.frame.maxY - b.origin.y) < 0.001) }
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func backgroundLayoutLandsAheadOfTheViewport() async throws {
        let engine = ListLayoutEngine(presenter: ListFixturePresenter(), motion: .none)
        engine.setViewport(width: 260, height: 600, scale: 2)
        engine.apply(ListFixture.make(count: 5_000).snapshot(), animated: false)
        let landed = AsyncStream<Void> { continuation in engine.onNeedsDisplay = { continuation.yield() } }
        _ = engine.frame(at: 1)
        var iterator = landed.makeAsyncIterator()
        _ = await iterator.next()
        #expect(engine.counters.backgroundLayouts > 0)
        // The next screen down is laid out already: scrolling to it lays out nothing on the main thread.
        let synchronous = engine.counters.syncLayouts
        engine.scroll(by: 500, phase: .wheel)
        let frame = engine.frame(at: 2)
        #expect(frame.blankRows == 0)
        #expect(engine.counters.syncLayouts - synchronous <= 2)
    }

    @MainActor @Test func aRowThatChangesIsLaidOutAgainAndOthersAreNot() {
        var fixture = ListFixture.make(count: 500)
        let engine = makeEngine(fixture)
        let first = engine.frame(at: 1)
        let target = first.rows.compactMap { $0.row }.first { $0.kind == ListFixture.RowKind.workspace }!
        let before = engine.counters.rowsLaidOut
        fixture.apply([.title(id: target.id, "Renamed workspace")])
        engine.apply(fixture.snapshot(), animated: false)
        _ = engine.frame(at: 2)
        #expect(engine.counters.rowsLaidOut - before == 1)
        #expect(engine.textFrame("title", ofRow: target.id) != nil)
    }

    /// `layOutVisible` lays out what the next frame shows, so the frame lays out nothing itself (a host laying rows out
    /// with its own views does it in the turn that changed them, not in the display link's tick).
    @MainActor @Test func rowsLaidOutAheadLeaveTheFrameNothingToLayOut() {
        let engine = makeEngine(ListFixture.make(count: 500))
        #expect(engine.layOutVisible() > 0)
        let first = engine.frame(at: 1)
        #expect(first.syncLayouts == 0)
        #expect(first.blankRows == 0)
        let target = first.rows.compactMap(\.row)[2]
        engine.invalidateRows([target.id])
        engine.scroll(by: 400, phase: .wheel)
        #expect(engine.layOutVisible() > 0)
        #expect(engine.layOutVisible() == 0)
        let next = engine.frame(at: 2)
        #expect(next.syncLayouts == 0)
        #expect(next.blankRows == 0)
    }

    @MainActor @Test func theRowTheReaderSeesStaysPutWhenRowsAreInsertedAbove() {
        var fixture = ListFixture.make(count: 500)
        let engine = makeEngine(fixture)
        engine.scroll(by: 3_000, phase: .wheel)
        let frame = engine.frame(at: 1)
        let anchor = frame.rows.filter { $0.index != nil }.min { $0.origin.y < $1.origin.y }!
        let anchorY = anchor.origin.y
        let extra = (0..<20).map { index in
            ListFixture.Workspace(id: "new\(index)", title: "New \(index)", detail: "main", groupID: nil, pinned: true,
                                  unread: 0, status: .idle, symbol: "terminal")
        }
        fixture.workspaces.insert(contentsOf: extra, at: 0)
        engine.apply(fixture.snapshot(), animated: false)
        let after = engine.frame(at: 2)
        let moved = after.rows.first { $0.id == anchor.id }
        #expect(moved != nil)
        #expect(abs((moved?.origin.y ?? 0) - anchorY) < 0.5)
    }
}

@Suite struct ListHeightIndexTests {
    @Test func agreesWithALinearScan() {
        var rng = SplitMix(seed: 42)
        var heights = (0..<997).map { _ in Double(10 + rng.next() % 60) }
        var index = ListHeightIndex(heights: heights)
        for _ in 0..<500 {
            let i = Int(rng.next() % UInt64(heights.count))
            let h = Double(rng.next() % 90)
            heights[i] = h
            index.set(i, h)
            let probe = Int(rng.next() % UInt64(heights.count))
            let top = heights[..<probe].reduce(0, +)
            #expect(abs(index.top(probe) - top) < 1e-6)
            let offset = Double(rng.next() % UInt64(max(1, heights.reduce(0, +))))
            let found = index.block(at: offset)
            var sum = 0.0, expected = heights.count - 1
            for (k, height) in heights.enumerated() {
                if sum + height > offset { expected = k; break }
                sum += height
            }
            #expect(found.index == expected || heights[found.index] == 0 || heights[expected] == 0)
        }
        #expect(abs(index.total - heights.reduce(0, +)) < 1e-6)
    }

    /// A probe of the frame the list would draw leaves the due frame due: the r19 pins stills showed the rows 4 pt up
    /// because the stills probe built a frame with `frame(at:)`, which cleared `needsDisplay` before the scroll's frame
    /// reached the screen.
    @MainActor @Test func aProbedFrameLeavesTheDueFrameDue() {
        let engine = makeEngine(ListFixture.make(count: 500))
        let first = engine.frame(at: 1)
        #expect(!engine.needsDisplay)
        engine.scroll(by: 200, phase: .wheel)
        #expect(engine.needsDisplay)
        let frames = engine.counters.frames
        let probe = engine.probeFrame(at: engine.now)
        #expect(probe.offset != first.offset)
        #expect(engine.needsDisplay)
        #expect(engine.lastFrame.offset == first.offset)
        #expect(engine.counters.frames == frames)
        // The drawn frame still comes, and matches the probe.
        let drawn = engine.frame(at: engine.now)
        #expect(drawn.offset == probe.offset)
        #expect(!engine.needsDisplay)
    }
}

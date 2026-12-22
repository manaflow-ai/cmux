@testable import CmuxMetalListCore
import Foundation
import Testing

/// Rows laid out in the background land on the main thread. When every one is below the last drawn row nothing on
/// screen moves, and the iPhone list's open drew a second whole frame for them anyway (about 1.5 ms, 2026-12-22):
/// such a landing now only tells the host the content height changed.
@Suite struct ListLandingTests {
    @MainActor private final class Calls {
        var geometry = 0
        var redraws = 0
    }

    /// `middle`: scrolled to half the list's height. The background lays out two screens each way past the frame's
    /// overscan, nearest first and at most 48 rows a batch: the rows below come to fewer, so rows above share it.
    @MainActor private func engine(middle: Bool) -> ListLayoutEngine {
        let engine = ListLayoutEngine(presenter: ListFixturePresenter(), motion: .none)
        engine.setViewport(width: 260, height: 600, scale: 2)
        engine.apply(ListFixture.make(count: 5_000).snapshot(), animated: false)
        if middle { engine.setOffset((engine.contentHeight / 2).rounded()) }
        return engine
    }

    /// Waits for the first landing after a frame and returns what it called.
    @MainActor private func land(_ engine: ListLayoutEngine, hook: Bool) async -> Calls {
        let calls = Calls()
        let landed = AsyncStream<Void> { continuation in
            if hook { engine.onGeometryChanged = { calls.geometry += 1; continuation.yield() } }
            engine.onNeedsDisplay = { calls.redraws += 1; continuation.yield() }
        }
        _ = engine.frame(at: 1)
        var iterator = landed.makeAsyncIterator()
        _ = await iterator.next()
        return calls
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func rowsLandingBelowTheScreenDrawNoFrame() async {
        let engine = engine(middle: false)
        let calls = await land(engine, hook: true)
        #expect(calls.geometry == 1)
        #expect(calls.redraws == 0)
        #expect(!engine.needsDisplay)
        #expect(engine.counters.landingsOffScreen == 1)
        #expect(engine.counters.backgroundLayouts > 0)
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func rowsLandingAboveTheScreenDraw() async {
        // In the middle one batch lands the rows below, then the ones above, which can move the anchor.
        let engine = engine(middle: true)
        let calls = await land(engine, hook: true)
        #expect(calls.redraws == 1)
        #expect(calls.geometry == 0)
        #expect(engine.needsDisplay)
        #expect(engine.counters.landingsOffScreen == 0)
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func aHostWithoutTheHookDrawsEveryLanding() async {
        let engine = engine(middle: false)
        let calls = await land(engine, hook: false)
        #expect(calls.redraws == 1)
        #expect(engine.counters.landingsOffScreen == 0)
    }
}

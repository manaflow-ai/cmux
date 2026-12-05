import Foundation

/// The new pane's marks of an instant create bench run (`debug.bench_create`): `pane_ms`, the first frame with any of
/// the new pane's pixels on screen; `content_ms`, the first with its terminal's own picture; `confirmed_ms`, the
/// daemon's answer.
///
/// `confirmed` no time changes: when it holds as the visible frame's wait returns, it takes that frame's time. The
/// pixel marks are read only in a frame tick, and a mark is the tick after the first tick at which it holds. The
/// bench's clock and the layout's are two display-link clients on two schedulers (the app's and the window's), so
/// their order in one refresh is not fixed: a read after the layout's pass and before its commit sees a host that the
/// pass showed at its full model size, as no move of it is committed yet, and the frame of that tick shows it with
/// no room. The tick after is never early; it is one refresh late when the bench's clock ran first.
@MainActor
public final class BenchPaneMarks {
    /// What the window shows of the new (focused) pane now.
    public struct Pane: Sendable {
        /// The pane is the window's and shown: its presence is visible and no ancestor of its view is hidden.
        public var shown: Bool
        /// The width of its last frame inside the screen, in points (`LayoutRootView.shownWidth`).
        public var width: Double
        /// It hosts its content, a terminal that shows its own picture.
        public var content: Bool

        public init(shown: Bool, width: Double, content: Bool) {
            self.shown = shown
            self.width = width
            self.content = content
        }

        /// Any of its pixels are on screen: shown, with at least 1 pt of it inside the screen.
        var showsPixels: Bool { shown && width >= 1 }
    }

    private let watchesPane: Bool
    private let probe: () -> Pane?
    private let isConfirmed: () -> Bool
    private var pane: Double?
    private var content: Double?
    private var confirmed: Double?
    private var held = (pane: false, content: false)

    /// `watchesPane`: the command makes a new pane, so its pixel marks are read from `pane` (nil: no focused pane).
    /// Each check reads the window now.
    public init(watchesPane: Bool, pane: @escaping () -> Pane?, confirmed: @escaping () -> Bool) {
        self.watchesPane = watchesPane
        self.probe = pane
        self.isConfirmed = confirmed
    }

    /// The marks, read from the visible frame (`visible` ms, nil: no visible frame) on each frame tick of `frames` to
    /// at most 5 s later: pane, content, confirmed (ms from `start`; nil: never).
    public func read(visible: Double?, frames: BenchFrames, start: ContinuousClock.Instant) async -> (Double?, Double?, Double?) {
        if let visible {
            noteConfirmed(at: visible)
            if !done {
                let deadline = Self.ms(since: start) + 5_000
                _ = await frames.settled(until: { [self] in note(at: Self.ms(since: start)) }, start: start, window: 0, deadline: deadline)
            }
        }
        return (pane, content, confirmed)
    }

    private var done: Bool {
        confirmed != nil && (!watchesPane || (pane != nil && content != nil))
    }

    private func noteConfirmed(at ms: Double) {
        if confirmed == nil, isConfirmed() { confirmed = ms }
    }

    /// One frame tick at `ms`: true when every mark is in.
    private func note(at ms: Double) -> Bool {
        noteConfirmed(at: ms)
        if watchesPane {
            let shown = probe()
            let pixels = shown?.showsPixels ?? false
            let now = (pane: pixels, content: pixels && shown?.content == true)
            if pane == nil, now.pane, held.pane { pane = ms }
            if content == nil, now.content, held.content { content = ms }
            held = now
        }
        return done
    }

    private static func ms(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
    }
}

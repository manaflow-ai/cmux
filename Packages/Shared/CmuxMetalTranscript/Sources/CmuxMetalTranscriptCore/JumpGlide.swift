import Foundation

/// A scroll the reader asked for with a click (a footnote's number to its note, Jump to latest), ridden as the page rides its jumps
/// (`scrollMotion.ts` `animateScroll`, `threadMinimap/model.ts` `jumpDuration`, `JUMP_CURVE`): to where the target is by the
/// heights of each frame, and moved along when rows above change theirs. The reader's own scroll ends it.
struct JumpGlide {
    enum Goal: Equatable {
        /// A leaf of an item, just into view: over the view's top when `above`, else over its foot.
        case leaf(Int32, item: String, above: Bool)
        /// The chat's end.
        case end
        /// So far from where it began (a key that scrolls).
        case way(Double)
    }

    let goal: Goal
    /// Where it began, moved along with the rows.
    private(set) var from: Double
    private var last: Double
    private let start: Double, seconds: Double

    init(_ goal: Goal, from: Double, distance: Double, now: Double, still: Bool) {
        self.goal = goal; self.from = from; last = from; start = now
        // 200 ms for a short way, up to 400.
        seconds = still ? 0 : 0.2 + 0.2 * min(1, max(0, (abs(distance) - 150) / 500))
    }

    /// The view is at `offset`: further from where the ride left it than a rounding, the rows above it changed their heights.
    mutating func settle(at offset: Double) {
        if abs(offset - last) > 0.5 { from += offset - last }
        last = offset
    }

    /// The offset at `now` on the way to `target`, and whether it is there.
    mutating func step(to target: Double, now: Double) -> (offset: Double, done: Bool) {
        let t = seconds > 0 ? min(1, max(0, (now - start) / seconds)) : 1
        last = from + (target - from) * Self.curve(t)
        return (last, t >= 1)
    }

    /// `cubic-bezier(0.35, 0.05, 0, 1)` at `t`.
    static func curve(_ t: Double) -> Double {
        guard t > 0, t < 1 else { return max(0, min(1, t)) }
        func at(_ s: Double, _ a: Double, _ b: Double) -> Double { ((1 - 3 * b + 3 * a) * s + (3 * b - 6 * a)) * s * s + 3 * a * s }
        var low = 0.0, high = 1.0
        for _ in 0..<24 {
            let middle = (low + high) / 2
            if at(middle, 0.35, 0) < t { low = middle } else { high = middle }
        }
        return at((low + high) / 2, 0.05, 1)
    }
}

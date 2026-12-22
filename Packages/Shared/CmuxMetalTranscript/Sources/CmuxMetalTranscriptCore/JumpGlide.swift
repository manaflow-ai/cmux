import Foundation

/// A scroll the reader asked for with a click (a footnote's number to its note), ridden as the page rides its jumps
/// (`scrollMotion.ts` `animateScroll`, `threadMinimap/model.ts` `jumpDuration`, `JUMP_CURVE`): to where the target is by the
/// heights of each frame, and moved along when rows above change theirs. The reader's own scroll ends it.
struct JumpGlide {
    /// The item, and the leaf of it, to show.
    let item: String, leaf: Int32
    /// Whether it comes in over the view's top (else over its foot).
    let above: Bool
    private var from: Double, last: Double
    private let start: Double, seconds: Double

    init(item: String, leaf: Int32, above: Bool, from: Double, distance: Double, now: Double, still: Bool) {
        self.item = item; self.leaf = leaf; self.above = above; self.from = from; last = from; start = now
        // 200 ms for a short way, up to 400.
        seconds = still ? 0 : 0.2 + 0.2 * min(1, max(0, (abs(distance) - 150) / 500))
    }

    /// The offset at `now`, from the one there is, and whether it is there.
    mutating func step(_ offset: Double, to target: Double, now: Double) -> (offset: Double, done: Bool) {
        if abs(offset - last) > 0.5 { from += offset - last }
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

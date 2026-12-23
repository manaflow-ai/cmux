import Foundation

/// A scroll the reader asked for with a click or a key (a footnote's number to its note, Jump to latest, the next prompt) or a notch of
/// a wheel, ridden as the page rides it (`scrollMotion.ts` `animateScroll`, `wheelGlide.ts`): to where the target is by the
/// heights of each frame, and moved along when rows above change theirs. The reader's own scroll ends it.
struct JumpGlide {
    enum Goal: Equatable {
        /// A leaf of an item, just into view: over the view's top when `above`, else over its foot.
        case leaf(Int32, item: String, above: Bool)
        /// The chat's end.
        case end
        /// So far from where it began (a key that scrolls).
        case way(Double)
        /// An item, its top so far below the view's.
        case item(String, under: Double)
    }

    /// How long it takes, and how it eases.
    enum Pace {
        /// 200 ms for a short way, up to 400 (`threadMinimap/model.ts` `jumpDuration`, `JUMP_CURVE`).
        case jump
        /// To the next prompt (`STEP_MS`, `STEP_CURVE`).
        case step
        /// A notch of a mouse's wheel, and one that comes while the last is still on its way (`installWheelGlide`).
        case notch, spin

        func seconds(for distance: Double) -> Double {
            self == .jump ? 0.2 + 0.2 * min(1, max(0, (abs(distance) - 150) / 500)) : 0.18
        }

        func eased(_ t: Double) -> Double {
            switch self {
            case .jump: HoverReveal.eased(t, 0.35, 0.05, 0, 1)
            case .step: HoverReveal.eased(t, 0.3, 0.2, 0, 1)
            case .notch: HoverReveal.eased(t, 0.22, 1, 0.36, 1)
            case .spin: HoverReveal.eased(t, 0.33, 1, 0.68, 1)
            }
        }
    }

    let goal: Goal
    /// Where it began, moved along with the rows.
    private(set) var from: Double
    private var last: Double
    private let start: Double, seconds: Double, pace: Pace

    init(_ goal: Goal, from: Double, distance: Double, now: Double, still: Bool, pace: Pace = .jump) {
        self.goal = goal; self.from = from; last = from; start = now; self.pace = pace
        seconds = still ? 0 : pace.seconds(for: distance)
    }

    /// The view is at `offset`: further from where the ride left it than a rounding, the rows above it changed their heights.
    mutating func settle(at offset: Double) {
        if abs(offset - last) > 0.5 { from += offset - last }
        last = offset
    }

    /// The offset at `now` on the way to `target`, and whether it is there.
    mutating func step(to target: Double, now: Double) -> (offset: Double, done: Bool) {
        let t = seconds > 0 ? min(1, max(0, (now - start) / seconds)) : 1
        last = from + (target - from) * pace.eased(t)
        return (last, t >= 1)
    }
}

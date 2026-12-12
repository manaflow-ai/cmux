#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import QuartzCore
import Testing
import UIKit

/// The list's slide to its newest end never sets an offset past the scroll view's range. PagedList
/// stress 48103586983 (STRESS-up-medium-edits, `spring=true trail=o+18.0,n-2.0`): rows above the newest
/// end shrank mid-slide, the spring's carried velocity set the offset past the new newest end, and UIKit
/// pulled it back by 2 pt outside any pass of the list's, a move under the row being read that nothing
/// explained.
@MainActor
@Suite struct PagedListSpringRangeTests {
    /// A spring driven frame by frame at 120 Hz against a fake scroll view that holds what it is given.
    private func slide(goal: @escaping () -> CGFloat, limited: Bool, frames: Int, onFrame: (Int) -> Void = { _ in })
        -> (applied: [CGFloat], upper: [CGFloat]) {
        let spring = PagedListScrollSpring(response: 0.4)
        var offset: CGFloat = 0
        var applied: [CGFloat] = []
        var upper: [CGFloat] = []
        spring.target = goal
        spring.current = { offset }
        spring.apply = { y in
            offset = y
            applied.append(y)
            upper.append(goal())
        }
        if limited { spring.limits = { 0 ... goal() } }
        spring.run(from: 0)
        var now = CACurrentMediaTime()
        for frame in 0 ..< frames where spring.isRunning {
            onFrame(frame)
            now += 1.0 / 120
            spring.advance(to: now)
        }
        spring.stop()
        return (applied, upper)
    }

    @Test func aTargetThatDropsMidSlideIsNotOvershot() {
        var newestEnd: CGFloat = 1000
        let drop: (Int) -> Void = { frame in if frame == 12 { newestEnd = 560 } }
        let unlimited = slide(goal: { newestEnd }, limited: false, frames: 240, onFrame: drop)
        newestEnd = 1000
        let unlimitedPast = zip(unlimited.applied, unlimited.upper).map { $0 - $1 }.max() ?? 0
        // The case is real: without the range the spring sets an offset past the newest end.
        #expect(unlimitedPast > 0.5, "the dropped target must catch the spring mid-flight (\(unlimitedPast))")

        let limited = slide(goal: { newestEnd }, limited: true, frames: 240, onFrame: drop)
        for (y, end) in zip(limited.applied, limited.upper) {
            #expect(y <= end + 0.001, "the spring set \(y), past the newest end \(end)")
        }
        #expect(limited.applied.last == 560, "the slide still ends at the newest end")
    }

    @Test func aSteadyTargetSlidesTheSameWithTheRange() {
        let unlimited = slide(goal: { 800 }, limited: false, frames: 240)
        let limited = slide(goal: { 800 }, limited: true, frames: 240)
        // Within 0.01 pt, not equal: `run` stamps its start from the clock, so each slide's first frame
        // differs by the microseconds between two runs (about 1e-4 pt on a fleet Mac, kit run a5e2e7a3).
        #expect(unlimited.applied.count == limited.applied.count)
        for (a, b) in zip(unlimited.applied, limited.applied) {
            #expect(abs(a - b) < 0.01, "the range moved a steady slide: \(a) vs \(b)")
        }
        #expect(limited.applied.last == 800, "the slide ends at the newest end")
    }
}
#endif

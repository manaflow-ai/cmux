import CoreGraphics
import Foundation
import SwiftUI

/// A page swipe's landing while it runs, kept so the next swipe can catch it (Aziz, 2026-12-19:
/// "quick successive swipes interrupt the running page transition and page immediately (today
/// you must wait for the transition to end)").
///
/// SwiftUI runs the landing's spring and never says where the page is in between, so the landing
/// is kept as its own description (`from`, `to`, when it started, its curve) and read with the
/// same `Spring` SwiftUI runs it on (`offset(at:)`). A finger that comes down and moves while it
/// runs takes the page from exactly there (`ContentPaging.caughtOffset`), as a paging scroll view
/// stops under the finger, instead of waiting for the landing to end.
struct PageSettle: Equatable, Sendable {
    /// How the landing moves: the swipe spring leaving the finger's speed (`unitVelocity`, the share
    /// of the travel per second, SwiftUI's `interpolatingSpring` velocity), or, with Reduce Motion,
    /// an ease in and out of `duration` seconds (`TabsKitTheme.Motion.resolve`).
    enum Curve: Equatable, Sendable {
        case spring(unitVelocity: Double)
        case ease(duration: Double)
    }

    /// The swipe spring (`TabsKitTheme.Motion.swipe`): response 0.40 s, damping 0.9.
    static let response = 0.40
    static let dampingRatio = 0.9
    /// Reduce Motion's ease (`TabsKitTheme.Motion.resolve`).
    static let reducedDuration = 0.18

    /// The page's offset when the landing started and where it ends (points, as `swipeOffset`).
    var from: CGFloat
    var to: CGFloat
    /// When it started (`CACurrentMediaTime`, seconds).
    var start: TimeInterval
    var curve: Curve
    /// The tab it heads to, an index into the swipe's pages (`ContentPagingBox.pages`).
    var target: Int

    init(from: CGFloat, to: CGFloat, start: TimeInterval, curve: Curve, target: Int) {
        self.from = from
        self.to = to
        self.start = start
        self.curve = curve
        self.target = target
    }

    /// The landing for a release at `velocity` (points per second) from `from` to `to`: the swipe
    /// spring at the finger's speed, or Reduce Motion's ease.
    init(from: CGFloat, to: CGFloat, velocity: CGFloat, start: TimeInterval, reduceMotion: Bool, target: Int) {
        let curve: Curve = reduceMotion ? .ease(duration: Self.reducedDuration)
            : .spring(unitVelocity: ContentPaging.unitVelocity(velocity: velocity, from: from, to: to))
        self.init(from: from, to: to, start: start, curve: curve, target: target)
    }

    /// The animation SwiftUI runs it on: the curve `offset(at:)` reads.
    var animation: Animation {
        switch curve {
        case .spring(let unit):
            .interpolatingSpring(Spring(response: Self.response, dampingRatio: Self.dampingRatio), initialVelocity: unit)
        case .ease(let duration):
            .easeInOut(duration: duration)
        }
    }

    /// Where the page is `time` seconds into the clock (`CACurrentMediaTime`): `from` before it
    /// starts, `to` once it has settled.
    func offset(at time: TimeInterval) -> CGFloat {
        let elapsed = max(0, time - start)
        let travel = to - from
        guard abs(travel) > 0.01 else { return to }
        switch curve {
        case .spring(let unit):
            let spring = Spring(response: Self.response, dampingRatio: Self.dampingRatio)
            guard elapsed < spring.settlingDuration else { return to }
            let moved = spring.value(target: Double(travel), initialVelocity: unit * Double(travel), time: elapsed)
            return from + CGFloat(moved)
        case .ease(let duration):
            guard duration > 0, elapsed < duration else { return to }
            return from + travel * CGFloat(UnitCurve.easeInOut.value(at: elapsed / duration))
        }
    }
}

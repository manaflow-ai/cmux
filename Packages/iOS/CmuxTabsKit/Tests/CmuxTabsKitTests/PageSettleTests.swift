@testable import CmuxTabsKit
import CoreGraphics
import Foundation
import Testing

/// Quick successive page swipes catch the running landing (Aziz, 2026-12-19: "quick successive
/// swipes interrupt the running page transition and page immediately"): where the landing has the
/// page at any moment (`PageSettle`), how a caught swipe follows the finger (`caughtOffset`) and
/// where it settles (`caughtTarget`).
struct PageSettleTests {
    private let width: CGFloat = 402

    // MARK: Where the landing has the page

    /// It starts where the finger left the page, ends where it heads, and moves only toward it.
    @Test func springRunsFromTheReleaseToTheTarget() {
        let settle = PageSettle(from: -150, to: -402, velocity: 0, start: 10, reduceMotion: false, target: 2)
        #expect(settle.offset(at: 10) == -150)
        #expect(settle.offset(at: 9) == -150)
        #expect(settle.offset(at: 20) == -402)
        var last: CGFloat = -150
        for step in 1...40 {
            let now = settle.offset(at: 10 + Double(step) * 0.01)
            #expect(now <= last + 0.5, "step \(step): \(now) after \(last)")
            last = now
        }
        // The swipe spring (0.40 s, damping 0.9) is most of the way there in a quarter second.
        #expect(settle.offset(at: 10.25) < -330)
    }

    /// Thrown at the finger's speed, the page leaves faster than from rest (`unitVelocity`).
    @Test func aFlingStartsTheLandingAtTheFingersSpeed() {
        let still = PageSettle(from: -100, to: -402, velocity: 0, start: 0, reduceMotion: false, target: 2)
        let thrown = PageSettle(from: -100, to: -402, velocity: -2_400, start: 0, reduceMotion: false, target: 2)
        #expect(thrown.offset(at: 0.03) < still.offset(at: 0.03) - 20)
        if case .spring(let unit) = thrown.curve { #expect(unit > 0) } else { Issue.record("a spring") }
    }

    /// Reduce Motion: the theme's 0.18 s ease, read on the same curve SwiftUI runs it on.
    @Test func reduceMotionIsAnEaseInAndOut() {
        let settle = PageSettle(from: 0, to: -402, velocity: -3_000, start: 0, reduceMotion: true, target: 1)
        #expect(settle.curve == .ease(duration: 0.18))
        #expect(abs(settle.offset(at: 0.09) - -201) < 1)
        #expect(settle.offset(at: 0.18) == -402)
    }

    /// A spring back to the tab it started on (a short swipe) is a landing too.
    @Test func noTravelIsAlreadyThere() {
        let settle = PageSettle(from: 0, to: 0, velocity: 0, start: 0, reduceMotion: false, target: 1)
        #expect(settle.offset(at: 0) == 0)
        #expect(settle.offset(at: 0.1) == 0)
    }

    // MARK: A caught swipe follows the finger

    /// From where the landing had the page, 1:1, across as many tabs as the finger goes.
    @Test func caughtSwipeFollowsFromWhereItCaughtThePage() {
        // Tab 1 of 5, the landing to tab 2 caught at -300: the finger's 50 points add to it.
        #expect(ContentPaging.caughtOffset(base: -300, translation: -50, index: 1, count: 5, width: width) == -350)
        #expect(ContentPaging.caughtOffset(base: -300, translation: 100, index: 1, count: 5, width: width) == -200)
        // Past the next tab: no cap at one page (the row runs through the tabs).
        #expect(ContentPaging.caughtOffset(base: -380, translation: -300, index: 1, count: 5, width: width) == -680)
    }

    /// Past the first or the last tab the page rubber-bands, as a paging scroll view at its end.
    @Test func caughtSwipeBandsPastEitherEnd() {
        // 3 tabs, on tab 1: the first is at +402, the last at -402.
        let pastLast = ContentPaging.caughtOffset(base: -380, translation: -200, index: 1, count: 3, width: width)
        #expect(pastLast < -width && pastLast > -width - 0.55 * 178 - 0.01)
        let pastFirst = ContentPaging.caughtOffset(base: 380, translation: 200, index: 1, count: 3, width: width)
        #expect(pastFirst > width && pastFirst < width + 0.55 * 178 + 0.01)
        // A single tab: both ends are the tab itself.
        #expect(ContentPaging.caughtOffset(base: 0, translation: -50, index: 0, count: 1, width: width) < 0)
        #expect(ContentPaging.caughtOffset(base: 0, translation: -50, index: 0, count: 1, width: width) > -50)
    }

    // MARK: Where a caught swipe settles

    /// Each of several quick flicks moves one tab past where the last one headed, wherever the
    /// page was when the next caught it.
    @Test func eachQuickFlickMovesOneTab() {
        let fling = ContentPaging.flingVelocity * 4
        // Heading to 2, caught at 1.2 (the landing had barely started): a flick on goes to 3.
        #expect(ContentPaging.caughtTarget(position: 1.2, heading: 2, count: 6, velocity: -fling) == 3)
        // Heading to 2, caught at 1.95: still 3, not 2.
        #expect(ContentPaging.caughtTarget(position: 1.95, heading: 2, count: 6, velocity: -fling) == 3)
        // Back: heading to 3, a flick back goes to 2.
        #expect(ContentPaging.caughtTarget(position: 2.8, heading: 3, count: 6, velocity: fling) == 2)
        // A finger that dragged the row past the next tab goes on to the one after it.
        #expect(ContentPaging.caughtTarget(position: 3.4, heading: 2, count: 6, velocity: -fling) == 4)
    }

    /// The rapid trace from the simulator (2026-12-19): three flicks of 230 pt at 2,300 pt/s from
    /// tab 1, each caught mid-landing, land on 2, 3 and 4.
    @Test func simulatorTraceLandsOneTabPerFlick() {
        let v = -ContentPaging.flingVelocity * 7.6
        #expect(ContentPaging.caughtTarget(position: 1.14, heading: 1, count: 10, velocity: v) == 2)
        #expect(ContentPaging.caughtTarget(position: 1.86, heading: 2, count: 10, velocity: v) == 3)
        #expect(ContentPaging.caughtTarget(position: 2.66, heading: 3, count: 10, velocity: v) == 4)
    }

    /// A slow release settles on the nearest tab; the ends hold.
    @Test func slowReleaseSettlesOnTheNearestTab() {
        #expect(ContentPaging.caughtTarget(position: 2.4, heading: 2, count: 6, velocity: 0) == 2)
        #expect(ContentPaging.caughtTarget(position: 2.6, heading: 2, count: 6, velocity: -50) == 3)
        #expect(ContentPaging.caughtTarget(position: 5.3, heading: 5, count: 6, velocity: -3_000) == 5)
        #expect(ContentPaging.caughtTarget(position: -0.2, heading: 0, count: 6, velocity: 3_000) == 0)
        #expect(ContentPaging.caughtTarget(position: 0, heading: 0, count: 0, velocity: 0) == 0)
    }

    // MARK: Where a swipe may start

    @Test func barSurfacePagesOnlyFromTheBar() {
        #expect(ContentPaging.surfaceAllows(.page, onBar: false))
        #expect(ContentPaging.surfaceAllows(.page, onBar: true))
        #expect(!ContentPaging.surfaceAllows(.bar, onBar: false))
        #expect(ContentPaging.surfaceAllows(.bar, onBar: true))
        #expect(ContentPaging.Surface(switchValue: "bar") == .bar)
        #expect(ContentPaging.Surface(switchValue: "junk") == .page)
    }
}

/// The bottom bar's tab controls (`BarNavigator`): the dots' window, a scrub, a tap's step.
struct BarNavigatorTests {
    @Test func defaultIsTheChromelessScrub() {
        #expect(BarNavigator.Style.defaultStyle == .scrub)
        #expect(BarNavigator.Style(switchValue: "dots") == .dots)
        #expect(BarNavigator.Style(switchValue: "") == .scrub)
    }

    /// Up to nine dots show every tab; with more, a window of nine around the active one.
    @Test func dotsWindowFollowsTheActiveTab() {
        #expect(BarNavigator.dotWindow(count: 4, active: 2) == 0..<4)
        #expect(BarNavigator.dotWindow(count: 9, active: 8) == 0..<9)
        #expect(BarNavigator.dotWindow(count: 20, active: 0) == 0..<9)
        #expect(BarNavigator.dotWindow(count: 20, active: 10) == 6..<15)
        #expect(BarNavigator.dotWindow(count: 20, active: 19) == 11..<20)
        #expect(BarNavigator.dotWindow(count: 0, active: 0).isEmpty)
    }

    /// The window's end dots shrink only where more tabs lie beyond them.
    @Test func endDotsShrinkWhenThereAreMore() {
        let window = BarNavigator.dotWindow(count: 20, active: 10)
        #expect(BarNavigator.dotScale(index: 6, window: window, count: 20) == 0.5)
        #expect(BarNavigator.dotScale(index: 7, window: window, count: 20) == 0.75)
        #expect(BarNavigator.dotScale(index: 10, window: window, count: 20) == 1)
        #expect(BarNavigator.dotScale(index: 14, window: window, count: 20) == 0.5)
        let first = BarNavigator.dotWindow(count: 20, active: 0)
        #expect(BarNavigator.dotScale(index: 0, window: first, count: 20) == 1)
    }

    @Test func scrubCountsTabsByTravelAndHoldsAtTheEnds() {
        let pitch = BarNavigator.scrubPitch
        #expect(BarNavigator.scrubIndex(start: 3, translation: 0, pitch: pitch, count: 8) == 3)
        #expect(BarNavigator.scrubIndex(start: 3, translation: pitch * 2.4, pitch: pitch, count: 8) == 5)
        #expect(BarNavigator.scrubIndex(start: 3, translation: -pitch * 1.9, pitch: pitch, count: 8) == 2)
        #expect(BarNavigator.scrubIndex(start: 3, translation: pitch * 40, pitch: pitch, count: 8) == 7)
        #expect(BarNavigator.scrubIndex(start: 3, translation: -pitch * 40, pitch: pitch, count: 8) == 0)
        // Right to left: the finger moving right goes back.
        #expect(BarNavigator.scrubIndex(start: 3, translation: pitch * 2, pitch: pitch, count: 8, rightToLeft: true) == 1)
    }

    @Test func tapStepsTowardItsHalf() {
        #expect(BarNavigator.tapStep(x: 10, width: 100, active: 2, count: 5) == 1)
        #expect(BarNavigator.tapStep(x: 90, width: 100, active: 2, count: 5) == 3)
        #expect(BarNavigator.tapStep(x: 10, width: 100, active: 0, count: 5) == nil)
        #expect(BarNavigator.tapStep(x: 90, width: 100, active: 4, count: 5) == nil)
        #expect(BarNavigator.tapStep(x: 90, width: 100, active: 2, count: 5, rightToLeft: true) == 1)
    }

    /// Quick taps while a landing runs go one past where it heads, as quick swipes do.
    @Test func chainedStepsCountFromWhereTheLandingHeads() {
        #expect(BarNavigator.chainedStep(heading: 3, active: 2, by: 1, count: 6) == 4)
        #expect(BarNavigator.chainedStep(heading: nil, active: 2, by: 1, count: 6) == 3)
        #expect(BarNavigator.chainedStep(heading: 5, active: 4, by: 1, count: 6) == nil)
    }
}

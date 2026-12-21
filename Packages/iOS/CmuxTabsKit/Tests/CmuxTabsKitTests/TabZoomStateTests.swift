@testable import CmuxTabsKit
import CoreGraphics
import Testing

struct TabZoomStateTests {
    private func run(_ s: inout TabZoomState, seconds: Double) {
        var t = 0.0
        while t < seconds {
            s.step(1.0 / 60)
            t += 1.0 / 60
        }
    }

    /// The screen's body reads the zoom's course, not its frames: it stays the same through every
    /// frame of a zoom and changes when the zoom settles or turns.
    @Test func theCourseHoldsThroughAZoomsFrames() {
        var s = TabZoomState()
        s.go(toOverview: true)
        let course = ZoomCourse(s)
        #expect(course.phase == .animating && course.headingToOverview)
        var progress: [Double] = []
        for _ in 0..<8 {
            s.step(1.0 / 60)
            progress.append(s.progress)
            #expect(ZoomCourse(s) == course)
        }
        #expect(Set(progress).count == progress.count)
        s.go(toOverview: false)
        #expect(ZoomCourse(s) != course && !ZoomCourse(s).headingToOverview)
        run(&s, seconds: 1)
        #expect(ZoomCourse(s).phase == .page && ZoomCourse(s).pageInteractive)
    }

    /// A card tapped while the grid arrives (`TabZoomDriver.openWhileArriving`): the tapped card's
    /// zoom starts from rest on its card while the cut-short flight goes on to its own card; the
    /// grid, no further along than either, moves on with no jump.
    @Test func aCutShortFlightArrivesWhileTheTappedCardOpens() {
        var flight = TabZoomState()
        flight.go(toOverview: true)
        for _ in 0..<9 { flight.step(1.0 / 60) }
        let cutAt = flight.progress
        #expect(cutAt > 0.5 && cutAt < 0.95)
        var departing: TabZoomState? = flight
        var opening = flight
        opening.jump(toOverview: true)
        opening.go(toOverview: false)
        #expect(opening.phase == .animating && !opening.headingToOverview && opening.progress == 1)
        func shown() -> Double { min(min(1, max(0, opening.progress)), departing.map { min(1, max(0, $0.progress)) } ?? 1) }
        var last = shown()
        #expect(abs(last - cutAt) < 1e-9)
        var frames = 0
        while departing != nil, frames < 60 {
            departing?.step(1.0 / 60)
            if let d = departing, d.phase != .animating || d.arrivedAtOverview { departing = nil }
            opening.step(1.0 / 60)
            frames += 1
            let now = shown()
            // One frame of either curve, never a cut.
            #expect(abs(now - last) < 0.13)
            last = now
        }
        #expect(departing == nil && frames <= 10)
        #expect(opening.phase == .animating && !opening.headingToOverview)
    }

    @Test func opensAndClosesAndSettles() {
        var s = TabZoomState()
        #expect(s.pageInteractive && !s.gridInteractive)
        s.go(toOverview: true)
        #expect(s.phase == .animating && !s.pageInteractive && !s.gridInteractive)
        run(&s, seconds: 1)
        #expect(s.phase == .overview && s.progress == 1 && s.gridInteractive)
        s.go(toOverview: false)
        run(&s, seconds: 1)
        #expect(s.phase == .page && s.progress == 0 && s.pageInteractive)
    }

    /// The freeze: after (+), opening the new tab and going back to the grid,
    /// repeated, the grid must always end up interactive.
    @Test func repeatedNewTabAndBackNeverLeavesTheGridBlocked() {
        var s = TabZoomState(overview: true)
        for i in 0..<20 {
            s.openNewTab()  // (+)
            run(&s, seconds: Double(i % 3) * 0.1)  // sometimes interrupted early
            s.go(toOverview: true)  // tabs button
            run(&s, seconds: 1.2)
            #expect(s.phase == .overview, "iteration \(i)")
            #expect(s.gridInteractive, "iteration \(i)")
        }
    }

    private func timeTo(_ level: Double, _ s: inout TabZoomState) -> Double {
        var t = 0.0
        while s.progress > level, t < 1 {
            s.step(1.0 / 600)
            t += 1.0 / 600
        }
        return t * 1000
    }

    /// (+): Safari's start page grows on 0.27 / 1.03 from the first frame.
    @Test func newTabUsesSafarisSpring() {
        var s = TabZoomState(overview: true)
        s.openNewTab()
        #expect(s.phase == .animating && s.spring == .newTab)
        #expect(s.spring.response == 0.27 && s.spring.damping == 1.03)
        // An existing tab opens on toPage.
        var o = TabZoomState(overview: true)
        o.go(toOverview: false)
        #expect(o.spring == .toPage)
    }

    /// The last tab closed: the page replays Safari's curve and settles
    /// when it ends.
    @Test func lastTabStartPageReplaysSafari() {
        var s = TabZoomState(overview: true)
        s.openNewTab(spring: .afterLastClose)
        #expect(s.curve == .lastTab)
        run(&s, seconds: SafariCurve.lastTab.duration + 0.02)
        #expect(s.phase == .page)
    }

    @Test func newTabGrowsFromTheCentre() {
        let full = CGRect(x: 0, y: 0, width: 402, height: 874)
        let r = NewTabZoom.plus.rect(in: full)
        #expect(abs(r.midX - 201) < 0.01 && abs(r.midY - 437) < 0.01)
        #expect(abs(r.width / full.width - 0.7) < 0.001)
        #expect(NewTabZoom.lastTabClosed.fromLoneSlot && !NewTabZoom.lastTabClosed.blurs)
    }

    /// A tap mid-flight retargets: the zoom keeps its position and its
    /// velocity (no jump, no restart from rest) and the new target's spring
    /// takes it from there.
    @Test func reversalRetargetsFromPositionAndVelocity() {
        var s = TabZoomState()
        s.go(toOverview: true)
        run(&s, seconds: 0.13)
        let p = s.progress, v = s.velocity
        #expect(p > 0.3 && p < 0.9 && v > 0)
        s.go(toOverview: false)
        #expect(s.progress == p && s.velocity == v)
        #expect(s.target == 0 && s.spring == .reversalToPage && s.curve == nil)
        run(&s, seconds: 1.2)
        #expect(s.phase == .page && s.pageInteractive)

        s.go(toOverview: true)
        run(&s, seconds: 0.05)
        s.go(toOverview: false)
        run(&s, seconds: 0.1)
        let q = s.progress, w = s.velocity
        s.go(toOverview: true)
        #expect(s.progress == q && s.velocity == w && s.spring == .reversalToOverview)
    }

    /// Opening a card replays Safari's zoom in: its first 60 Hz frame moves
    /// 7–11 pt of the 225 pt card-to-page travel, as Safari's.
    @Test func openReplaysSafarisZoomIn() {
        var s = TabZoomState(overview: true)
        s.go(toOverview: false)
        #expect(s.curve == .zoomIn)
        s.step(1.0 / 60)
        let firstFrame = (1 - s.progress) * 225
        #expect(firstFrame >= 6 && firstFrame <= 11, "\(firstFrame) pt")
    }

    @Test func repeatedTogglesDuringAnimationAlwaysSettle() {
        var s = TabZoomState()
        for i in 0..<30 {
            s.go(toOverview: i % 2 == 0)
            run(&s, seconds: 0.05)
        }
        run(&s, seconds: 1.5)
        #expect(s.phase == .page || s.phase == .overview)
        #expect(s.gridInteractive != s.pageInteractive)
    }

    @Test func pinchCompletesPastHalfOrWithVelocityElseSpringsBack() {
        var s = TabZoomState()
        s.beginInteraction()
        s.updateInteraction(progress: 0.3, velocity: 0.2)
        #expect(s.endInteraction(velocity: 0.2, startedFromOverview: false) == false)
        run(&s, seconds: 1.2)
        #expect(s.phase == .page)

        s.beginInteraction()
        s.updateInteraction(progress: 0.3, velocity: 2)
        #expect(s.endInteraction(velocity: 2, startedFromOverview: false) == true)
        run(&s, seconds: 1.2)
        #expect(s.phase == .overview)

        s.beginInteraction()
        s.updateInteraction(progress: 0.7, velocity: 0)
        #expect(s.endInteraction(velocity: 0, startedFromOverview: true) == true)
        run(&s, seconds: 1.2)
        #expect(s.phase == .overview && s.gridInteractive)
    }

    @Test func toggleDuringPinchHandsOffWithVelocity() {
        var s = TabZoomState()
        s.beginInteraction()
        s.updateInteraction(progress: 0.4, velocity: 1)
        s.go(toOverview: true)
        #expect(s.phase == .animating && s.velocity == 1)
        run(&s, seconds: 1.2)
        #expect(s.phase == .overview)
    }

    /// A card tapped while the grid arrives opens when the page is on its card: the zoom ends
    /// there, within 2 pt of an iPhone page's width, about 0.27 s after it started moving,
    /// instead of 0.35 s later when Safari's curve has settled (2026-12-15: a card tapped right
    /// after the tabs button grew 0.84 s after the zoom out began).
    @Test func aZoomOutEndsEarlyOnceThePageIsOnItsCard() {
        var s = TabZoomState()
        s.go(toOverview: true)
        run(&s, seconds: 0.1)
        // `settleIfArrivedAtOverview` is mutating: called outside `#expect`, whose expansion takes the value immutably.
        let early = s.settleIfArrivedAtOverview()
        #expect(!early && s.phase == .animating)
        var t = 0.1
        while !s.arrivedAtOverview, t < 1 {
            s.step(1.0 / 60)
            t += 1.0 / 60
        }
        #expect(t > 0.2 && t < 0.35, "arrived after \(t) s")
        #expect(abs(1 - s.progress) <= TabZoomState.arrivedDistance)
        let settled = s.settleIfArrivedAtOverview()
        #expect(settled)
        #expect(s.phase == .overview && s.progress == 1 && s.gridInteractive)
        // The grid is settled: the card opens with Safari's zoom in from rest.
        s.go(toOverview: false)
        #expect(s.phase == .animating && s.curve == .zoomIn)
    }

    /// Only a zoom heading to the grid ends early: one turned back to the page, or a pinch,
    /// is left alone.
    @Test func onlyAZoomToTheGridEndsEarly() {
        var s = TabZoomState(overview: true)
        s.go(toOverview: false)
        run(&s, seconds: 0.02)
        let turnedBack = s.settleIfArrivedAtOverview()
        #expect(!turnedBack && s.phase == .animating)
        var pinched = TabZoomState()
        pinched.beginInteraction()
        pinched.updateInteraction(progress: 0.995, velocity: 0)
        let held = pinched.settleIfArrivedAtOverview()
        #expect(!held && pinched.phase == .interactive)
    }
}

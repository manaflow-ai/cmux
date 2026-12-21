@testable import CmuxTabsKit
import CoreGraphics
import Testing

/// The zoom as a flight sampled ahead (`ZoomTrajectory`), the page's frames made from it for the
/// render server (`PageFlightFrames`), and the hand-offs between flights: a reversal, a finger
/// grabbing a flight, a pinch let go, and the grid moving under a flight.
struct ZoomTrajectoryTests {
    private static let layout = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 12)

    private static func geometry(card index: Int = 3, variant: TabTransitionVariant = .safari) -> PageFrameGeometry {
        let l = layout
        return PageFrameGeometry(layout: l, full: l.seenRect, card: l.zoomEndpoint(index, contentOrigin: .zero, fallbackOffset: 0),
                                 cardScalesWithGrid: true, screenRadius: 55, cardRadius: l.cardRadius, leadingScreenRadius: nil,
                                 variant: variant, cardContentOffset: 0, closeSize: 30, drawsClose: true)
    }

    private func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 1e-6 && abs(a.minY - b.minY) < 1e-6 && abs(a.width - b.width) < 1e-6 && abs(a.height - b.height) < 1e-6
    }

    /// Stepped the old way, one 60 Hz frame at a time.
    private func stepped(_ start: TabZoomState, frames: Int) -> TabZoomState {
        var s = start
        for _ in 0..<frames { s.step(1.0 / 60, realTime: true) }
        return s
    }

    /// A spring flight sampled ahead is the flight the frame clock stepped: the same position at
    /// every frame, and it settles where the stepped one does.
    @Test func aSampledFlightIsTheSteppedFlight() {
        var s = TabZoomState(motion: .soft)
        s.go(toOverview: true)
        let flight = ZoomTrajectory(from: s)
        #expect(flight.end.phase == .overview && flight.end.progress == 1)
        #expect(flight.duration > 0.3 && flight.duration < ZoomTrajectory.maxDuration)
        for frame in [1, 5, 12, 24] {
            let a = flight.state(at: Double(frame) / 60).progress
            let b = stepped(s, frames: frame).progress
            #expect(abs(a - b) < 2e-3, "frame \(frame): \(a) vs \(b)")
        }
    }

    /// Safari's replayed curve runs on its own clock in a sampled flight: a tap's flight takes the
    /// curve's length and passes through the curve's own values.
    @Test func aReplayedCurveRunsInRealTime() {
        var s = TabZoomState(motion: .safari)
        s.go(toOverview: true)
        let flight = ZoomTrajectory(from: s)
        #expect(abs(flight.duration - SafariCurve.zoomOut.duration) < 2 * ZoomTrajectory.step)
        for t in [0.05, 0.1, 0.2] {
            #expect(abs(flight.sample(at: t).progress - SafariCurve.zoomOut.value(at: t)) < 1e-3)
        }
        #expect(flight.arrival != nil && flight.arrival! < flight.duration)
    }

    /// A reversal mid-flight (Tabs, then Done): the new flight starts where the old one is at that
    /// moment, at its velocity, so the frame after the tap continues the frame before it.
    @Test func aReversalContinuesFromTheFlightOnScreen() {
        var s = TabZoomState(motion: .safari)
        s.go(toOverview: true)
        let out = ZoomTrajectory(from: s)
        let at = 0.1
        var turned = out.state(at: at)
        let before = out.sample(at: at)
        turned.go(toOverview: false)
        let back = ZoomTrajectory(from: turned)
        #expect(back.start.target == 0 && back.end.phase == .page)
        #expect(abs(back.sample(at: 0).progress - before.progress) < 1e-12)
        #expect(abs(back.sample(at: 0).velocity - before.velocity) < 1e-9)
        // The first frame after the tap moves on at the old velocity as the new spring bends it: its
        // mean velocity lies between the velocity it starts with and the one it has a frame later.
        let frame = 1.0 / 60
        let next = back.sample(at: frame)
        let mean = (next.progress - before.progress) / frame
        #expect(mean >= min(before.velocity, next.velocity) - 1e-6 && mean <= max(before.velocity, next.velocity) + 1e-6)
        // And it does turn back.
        #expect(back.sample(at: 0.3).progress < before.progress)
    }

    /// A finger grabs a flight (a pinch mid-zoom): it holds the position the flight shows then.
    @Test func aFingerGrabsTheFlightWhereItIs() {
        var s = TabZoomState(motion: .safari)
        s.go(toOverview: false)
        s.jump(toOverview: true)
        s.go(toOverview: false)
        let flight = ZoomTrajectory(from: s)
        var grabbed = flight.state(at: 0.07)
        let shown = grabbed.progress
        grabbed.beginInteraction()
        #expect(grabbed.phase == .interactive && grabbed.progress == shown)
    }

    /// A pinch let go: the release flight starts at the finger's progress and velocity (no
    /// discontinuity) and settles on the side it was let go toward.
    @Test func aPinchReleaseStartsAtTheFingersVelocity() {
        var s = TabZoomState(motion: .safari)
        s.beginInteraction()
        s.updateInteraction(progress: 0.42, offset: CGVector(dx: 12, dy: -8), velocity: 2.4, offsetVelocity: CGVector(dx: 40, dy: 0))
        s.release(toOverview: true)
        let flight = ZoomTrajectory(from: s)
        #expect(flight.sample(at: 0).progress == 0.42 && flight.sample(at: 0).velocity == 2.4)
        #expect(flight.sample(at: 0).offset == CGVector(dx: 12, dy: -8))
        #expect(flight.sample(at: 1.0 / 60).progress > 0.42)
        #expect(flight.end.phase == .overview && flight.end.offset == .zero)
        // Let go the other way, it springs back to the page.
        var back = TabZoomState(motion: .safari)
        back.beginInteraction()
        back.updateInteraction(progress: 0.2, offset: .zero, velocity: -1, offsetVelocity: .zero)
        back.release(toOverview: false)
        #expect(ZoomTrajectory(from: back).end.phase == .page)
    }

    /// The page's frames for the render server end exactly where the settled card is drawn, and
    /// start where the settled page is: the hand-offs show no jump.
    @Test func theFlightsFramesMeetTheSettledPageAndCard() {
        let g = Self.geometry()
        var s = TabZoomState(motion: .safari)
        s.go(toOverview: true)
        let frames = PageFlightFrames(trajectory: ZoomTrajectory(from: s), geometry: g)
        let first = frames.frames[0], last = frames.frames[frames.frames.count - 1]
        #expect(first.rect == g.full)
        #expect(abs(first.scale - 1) < 1e-9)
        let card = g.cardFrame(g.card)
        #expect(near(last.rect, card.rect))
        #expect(abs(last.scale - card.scale) < 1e-9)
        #expect(abs(last.pageOrigin.x - card.pageOrigin.x) < 1e-6 && abs(last.pageOrigin.y - card.pageOrigin.y) < 1e-6)
        #expect(abs(last.radius - card.radius) < 1e-9 && abs(last.shadow - card.shadow) < 1e-9)
        #expect(zip(last.fadeAlphas, card.fadeAlphas).allSatisfy { abs($0 - $1) < 1e-9 })
        #expect(frames.keyTimes.first == 0 && frames.keyTimes.last == 1)
        #expect(frames.times.count == frames.frames.count)
        // Key frames are dense: between two of them the rect moves at a page's speed, never a jump.
        for i in 1..<frames.frames.count {
            let dt = frames.times[i] - frames.times[i - 1]
            #expect(dt > 0 && dt <= ZoomTrajectory.step + 1e-9)
            #expect(abs(frames.frames[i].rect.minY - frames.frames[i - 1].rect.minY) / CGFloat(dt) < 8000)
        }
    }

    /// The recorded motion ends where the page stops moving by a third of a point: inside the
    /// flight, and every frame after it is within that of the card.
    @Test func theMotionEndsWhereThePageStopsMoving() {
        let g = Self.geometry()
        var s = TabZoomState(motion: .safari)
        s.go(toOverview: true)
        let frames = PageFlightFrames(trajectory: ZoomTrajectory(from: s), geometry: g)
        let end = frames.motionEnd()
        #expect(end > frames.times[0] && end <= frames.times[frames.times.count - 1])
        let last = frames.frames[frames.frames.count - 1].rect
        for (t, f) in zip(frames.times, frames.frames) where t > end {
            #expect(abs(f.rect.minY - last.minY) <= 1.0 / 3 && abs(f.rect.maxX - last.maxX) <= 1.0 / 3)
        }
    }

    /// The grid moved under a flight (a workspace update added tabs, so the card is elsewhere):
    /// the rest of the flight eases to the new card from the frame on screen, and lands on it.
    @Test func aWorkspaceUpdateMidZoomReaimsWithoutAJump() {
        let old = Self.geometry(card: 3)
        let moved = old.retargeted(card: Self.layout.zoomEndpoint(7, contentOrigin: .zero, fallbackOffset: 0))
        var s = TabZoomState(motion: .safari)
        s.go(toOverview: true)
        let flight = ZoomTrajectory(from: s)
        let before = PageFlightFrames(trajectory: flight, geometry: old)
        let at = 0.12
        let i = before.times.firstIndex { $0 >= at }!
        let t = before.times[i]
        let after = PageFlightFrames(trajectory: flight, geometry: moved, from: t, blend: .init(from: old.card, start: t))
        #expect(after.times.first == t)
        #expect(after.frames[0] == before.frames[i])
        #expect(near(after.frames.last!.rect, moved.cardFrame(moved.card).rect))
        // Eased: no step bigger than the flight's own steps plus a share of the move.
        for k in 1..<after.frames.count {
            #expect(abs(after.frames[k].rect.minY - after.frames[k - 1].rect.minY) < 16)
        }
    }

    /// A flight from rest shows `headStart` of its motion before the render server gave its begin;
    /// once it has one, the flight runs on the media clock.
    @Test func aFlightRunsOnTheMediaClock() {
        var s = TabZoomState(motion: .safari)
        s.go(toOverview: true)
        var f = ZoomFlight(id: 1, trajectory: ZoomTrajectory(from: s), begin: nil, fromRest: true)
        #expect(f.elapsed(at: 100) == ZoomFlight.headStart)
        f.begin = 100
        #expect(abs(f.elapsed(at: 100.2) - 0.2) < 1e-9)
        #expect(f.state(at: 100 + f.trajectory.duration + 0.01).phase == .overview)
        #expect(f.settleTime == 100 + f.trajectory.duration)
    }

    /// The display's frames of a flight on the render server: counted from the commit, a skipped
    /// vsync is a missed frame, a turn is timed to the next frame shown.
    @Test func renderFramesCountTheDisplaysFrames() {
        let frame = 1.0 / 60
        var vsyncs = (0..<30).map { RenderFrames.Vsync(vsync: 10 + Double($0) * frame, target: 10 + Double($0 + 1) * frame) }
        let clean = RenderFrames(vsyncs: vsyncs, committed: 10.02, input: 10.0, settled: 10.4)
        #expect(clean.missed == 0 && clean.frames > 20)
        #expect(clean.inputMs > 20 && clean.inputMs < 40)
        vsyncs.remove(at: 12)
        let skipped = RenderFrames(vsyncs: vsyncs, committed: 10.02, input: 10.0, settled: 10.4, retargets: [10.1])
        #expect(skipped.missed == 1 && skipped.missedWorstMs > 30)
        #expect(skipped.retargetMs > 0 && skipped.retargetMs <= 17)
    }
}

import CoreGraphics
import Foundation

/// A committed zoom (a tap, Done, a card, a released pinch) as a function of time: the whole
/// flight is sampled once, when it starts or turns, from the same `TabZoomState` integration the
/// frame clock used to step, so every moment of it is known before the first frame is drawn.
///
/// This is what lets the flight run on the render server (`PageStage`): its frames are key
/// frames handed to Core Animation once, and the display shows them whatever the main thread is
/// doing. The main thread reads the same function at a frame's time (`state(at:)`) for what it
/// still draws itself, and a second input mid-flight turns the flight from the exact position and
/// velocity it has at that moment, so the new flight continues the old one with no jump and no
/// velocity step.
struct ZoomTrajectory: Equatable, Sendable {
    struct Sample: Equatable, Sendable {
        var progress: Double
        var velocity: Double
        var offset: CGVector
        var offsetVelocity: CGVector

        init(_ s: TabZoomState) {
            progress = s.progress
            velocity = s.velocity
            offset = s.offset
            offsetVelocity = s.offsetVelocity
        }
    }

    /// The sampling step: four samples per 60 Hz frame, two per 120 Hz frame. Core Animation
    /// interpolates linearly between them; at this step the spring's curvature between two
    /// samples is under a hundredth of a point on a full-screen page.
    static let step = 1.0 / 240
    /// A flight that has not settled by then settles there (no spring of the zoom runs this long).
    static let maxDuration = 3.0

    /// The flight at its start, and settled at its end.
    let start: TabZoomState
    let end: TabZoomState
    /// `samples[i]` is the flight `i * step` seconds after its start; the last is settled.
    let samples: [Sample]
    /// When the page is first on its card (`TabZoomState.arrivedAtOverview`), heading to the grid.
    let arrival: Double?

    /// Samples `state` (animating) until it settles. A state that is not animating is its own end.
    init(from state: TabZoomState) {
        start = state
        var s = state
        var out = [Sample(s)]
        var arrival: Double? = s.arrivedAtOverview ? 0 : nil
        let limit = Int(Self.maxDuration / Self.step)
        while s.phase == .animating, out.count <= limit {
            s.step(Self.step, realTime: true)
            out.append(Sample(s))
            if arrival == nil, s.arrivedAtOverview { arrival = Double(out.count - 1) * Self.step }
        }
        if s.phase == .animating {
            s.settleNow()
            out[out.count - 1] = Sample(s)
        }
        end = s
        samples = out
        self.arrival = arrival
    }

    /// Seconds from start to settle.
    var duration: Double { Double(samples.count - 1) * Self.step }

    /// The sample `t` seconds after the start (linear between samples; the end after it).
    func sample(at t: Double) -> Sample {
        guard t > 0 else { return samples[0] }
        let x = t / Self.step
        let i = Int(x)
        guard i + 1 < samples.count else { return samples[samples.count - 1] }
        let f = x - Double(i)
        let a = samples[i], b = samples[i + 1]
        func lerp(_ u: Double, _ v: Double) -> Double { u + (v - u) * f }
        func lerp(_ u: CGVector, _ v: CGVector) -> CGVector {
            CGVector(dx: u.dx + (v.dx - u.dx) * f, dy: u.dy + (v.dy - u.dy) * f)
        }
        var s = a
        s.progress = lerp(a.progress, b.progress)
        s.velocity = lerp(a.velocity, b.velocity)
        s.offset = lerp(a.offset, b.offset)
        s.offsetVelocity = lerp(a.offsetVelocity, b.offsetVelocity)
        return s
    }

    /// The zoom `t` seconds after the start: animating, at that moment's position and velocity, on
    /// the flight's target and spring; settled at and after `duration`.
    func state(at t: Double) -> TabZoomState {
        guard t < duration else { return end }
        guard t > 0 else { return start }
        let s = sample(at: t)
        var state = start
        state.resume(progress: s.progress, velocity: s.velocity, offset: s.offset, offsetVelocity: s.offsetVelocity)
        return state
    }

    /// The sample times for key frames from `from` seconds on, one per `step`, ending exactly at
    /// `duration` (so the last key frame is the settled end).
    func keyTimes(from: Double = 0) -> [Double] {
        let first = max(0, min(from, duration))
        var times: [Double] = []
        var t = first
        while t < duration - 1e-9 {
            times.append(t)
            t += Self.step
        }
        times.append(duration)
        return times
    }
}

/// One committed flight of the zoom: its trajectory, when it began on the media clock
/// (`CACurrentMediaTime`, the clock Core Animation and `CADisplayLink` use), and how it started.
struct ZoomFlight: Equatable, Sendable {
    /// Which flight this is (each start or turn is a new one).
    var id: Int
    var trajectory: ZoomTrajectory
    /// Media time of the trajectory's t = 0. Nil until the render server took the flight: a flight
    /// from rest starts with the commit that carries it (`PageStage`), after the tap's own update.
    var begin: Double?
    /// Started from a settled page or grid (a tap), not turned mid-flight or released from a
    /// finger: such a flight starts `headStart` into its trajectory, so the first frame the display
    /// shows already moves.
    var fromRest: Bool

    /// The first frame of a flight from rest shows this much of its motion (half a 60 Hz frame):
    /// the zoom used to take its first step in the call that started it.
    static let headStart = 1.0 / 120

    /// The trajectory's time at media time `now` (0 before the flight began).
    func elapsed(at now: Double) -> Double {
        guard let begin else { return fromRest ? Self.headStart : 0 }
        return max(0, now - begin)
    }

    /// The zoom at media time `now`.
    func state(at now: Double) -> TabZoomState { trajectory.state(at: elapsed(at: now)) }

    /// Media time the flight settles at (nil before it began).
    var settleTime: Double? { begin.map { $0 + trajectory.duration } }
}

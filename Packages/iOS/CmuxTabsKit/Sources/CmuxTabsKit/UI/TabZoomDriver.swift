#if os(iOS)
import Observation
import QuartzCore
import UIKit

/// Runs `TabZoomState`. A committed zoom (a tap, a released pinch) is a flight sampled ahead
/// (`ZoomFlight`): the page's stage (`renderer`, `PageStage`) hands it to the render server once,
/// and the display's frame clock here only reads the same flight at each frame's time for what the
/// main thread still draws (the bars' fade, the grid's settle) and to settle it. A finger drives
/// `state` directly. Actions mutate it through the methods below, which turn the running flight
/// from where it is on screen instead of queueing.
@MainActor
@Observable
final class TabZoomDriver {
    /// Changes on every frame of the zoom: read only by the views that draw a frame (the moving
    /// page's rect, the grid's settle, the bars' fade), and by gesture handlers.
    private(set) var state = TabZoomState(motion: TabZoomDriver.variant) {
        didSet {
            let c = ZoomCourse(state)
            if c != course { course = c }
        }
    }
    /// `state` between its frames (`ZoomCourse`): what the tabs screen's body reads.
    private(set) var course = ZoomCourse(TabZoomState(motion: TabZoomDriver.variant))
    /// The transition's taste (`-tabs-transition NAME`), read once per launch.
    nonisolated static let variant = TabTransitionVariant.fromEnvironment()
    /// The cards' close buttons and titles (their own clock after 0.96).
    private(set) var chrome = CardChrome()
    /// How far the page has zoomed toward its card: 0 on the page, 1 on the card (clamped).
    var progress: Double { min(1, max(0, state.progress)) }
    /// How far the grid shows: 0 on the page, 1 at rest (the spring may overshoot; clamped). While a
    /// cut-short flight finishes (`departing`) the grid is no further along than it is.
    var shown: Double {
        let page = min(1, max(0, state.progress))
        guard let departing else { return page }
        return min(page, min(1, max(0, departing.progress)))
    }
    /// A flight to the grid that a card tapped on the arriving grid cut short (`openWhileArriving`):
    /// it keeps its own position and curve, stepped on the same frames as `state`, until it is on its
    /// card (`TabZoomState.arrivedAtOverview`). The page it carried is drawn from a still of it.
    private(set) var departing: TabZoomState? {
        didSet { if (departing != nil) != isDeparting { isDeparting = departing != nil } }
    }
    /// Whether `departing` runs: what the screen's body reads to mount its layer.
    private(set) var isDeparting = false
    @ObservationIgnored var onSettle: ((TabZoomState.Phase) -> Void)?
    /// The zoom just turned toward the page (a tap, a reversal, a pinch
    /// released that way). Called in the same update as the change, before
    /// the page's content is held for the flight, so what the page lands
    /// with (its toolbar insets) is set before it moves, not after it lands.
    @ObservationIgnored var onHeadingToPage: (() -> Void)?
    /// A zoom that headed to the page was turned back to the grid (a tap on the tabs button, a
    /// pinch released that way) before it landed.
    @ObservationIgnored var onTurnedBackToOverview: (() -> Void)?
    /// Reduce Motion: the zoom is about to be a cut. Called before the state changes, while the
    /// screen still shows what it leaves.
    @ObservationIgnored var onReducedMotionCut: (() -> Void)?
    /// Draws the page's frames on the render server (`PageStage`); nil: the views draw `state`.
    @ObservationIgnored weak var renderer: PageStage?
    /// The committed flight running now (nil while settled or under a finger).
    @ObservationIgnored private var flight: ZoomFlight?
    @ObservationIgnored private var flights = 0
    /// The zoom as the display shows it now (the running flight at this moment), for a gesture
    /// that grabs it or measures from it; `state` is the last frame's.
    var current: TabZoomState { flight.map { $0.state(at: CACurrentMediaTime()) } ?? state }
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var lastTimestamp: CFTimeInterval?
    @ObservationIgnored private lazy var proxy = DisplayLinkProxy { [weak self] link in self?.tick(link) }

    func go(toOverview: Bool) { mutate { $0.go(toOverview: toOverview) } }
    func openNewTab(spring: ZoomSpring = .newTab) {
        #if DEBUG
        startKind = "newTab"
        #endif
        mutate { $0.openNewTab(spring: spring) }
    }
    func beginInteraction() { mutate { $0.beginInteraction() } }
    func updateInteraction(progress: Double, velocity: Double) { mutate { $0.updateInteraction(progress: progress, velocity: velocity) } }
    func updateInteraction(progress: Double, offset: CGVector, velocity: Double, offsetVelocity: CGVector) {
        mutate { $0.updateInteraction(progress: progress, offset: offset, velocity: velocity, offsetVelocity: offsetVelocity) }
    }
    func release(toOverview: Bool) { mutate { $0.release(toOverview: toOverview) } }
    @discardableResult
    func endInteraction(velocity: Double, startedFromOverview: Bool) -> Bool {
        var toOverview = false
        mutate { toOverview = $0.endInteraction(velocity: velocity, startedFromOverview: startedFromOverview) }
        return toOverview
    }
    func jump(toOverview: Bool) { mutate { $0.jump(toOverview: toOverview) } }

    /// A card was tapped while the zoom still headed to the grid: the tapped card opens now, from
    /// rest on its card, and the flight it cut short goes on by itself (`departing`), so the tap
    /// does not wait for the page to land (about 100 ms of the 270 ms flight are left 180 ms after
    /// the tabs button). False when no zoom headed to the grid.
    @discardableResult
    func openWhileArriving() -> Bool {
        guard state.phase == .animating, state.target == 1, !UIAccessibility.isReduceMotionEnabled else { return false }
        #if DEBUG
        if frameLog.isRunning { finishFrameLog(phase: "handoff") }
        startKind = "tap"
        #endif
        syncFlight(at: CACurrentMediaTime())
        departing = state
        restarting = true
        mutate {
            $0.jump(toOverview: true)
            $0.go(toOverview: false)
        }
        restarting = false
        return true
    }
    /// `openWhileArriving` is starting a zoom from rest out of a running one.
    @ObservationIgnored private var restarting = false

    /// A card was tapped while the grid was still arriving: the zoom to the grid ends as soon as
    /// the page is on its card (`TabZoomState.arrivedAtOverview`), now when it already is, so
    /// `onSettle` opens the card then and not after the curve's settling tail.
    func endOnArrival() {
        endsOnArrival = true
        mutate { _ = $0.settleIfArrivedAtOverview() }
    }
    @ObservationIgnored private var endsOnArrival = false

    // A zoom from rest (the tabs button, Done, a card, (+)) begins with the commit that carries it
    // (`PageStage.render`), `ZoomFlight.headStart` into its motion, so the first frame the display
    // shows after the tap already moves; nothing waits for a frame of the main thread's clock.

    #if DEBUG
    /// Frame times of each zoom that runs on its own to a settle (`CMUX_TABS_FRAME_LOG=1`): one
    /// JSON line per settled zoom in `Documents/tabs-zoom-frames.jsonl` and on stdout
    /// (`TABZOOM_FRAMES`), read by TabZoomFrameTimeUITests and TabZoomStressUITests. A zoom
    /// started from rest is timed from the touch that started it (`TransitionProbe`), a released
    /// pinch or swipe from its lift.
    @ObservationIgnored private var frameLog = ZoomFrameLog()
    nonisolated static let logsFrames = ProcessInfo.processInfo.environment["CMUX_TABS_FRAME_LOG"] == "1"
    @ObservationIgnored private var nominalFrame = 1.0 / 60
    /// What the next zoom from rest is, when not a tap or a release (`newTab`).
    @ObservationIgnored private var startKind: String?
    /// The display's frames while a flight runs on the render server (`RenderFrameClock`), the
    /// commit that carried it, and the inputs that turned it: what the display showed, beside the
    /// main thread's frames (`frameLog`, the display link here).
    @ObservationIgnored private var renderClock: RenderFrameClock?
    /// The render server's presented frames over the same window (`PresentProbe`, a bench's).
    @ObservationIgnored private var presentProbe: PresentProbe?
    @ObservationIgnored private var renderedFlight = false
    @ObservationIgnored private var renderRetargets: [Double] = []

    init() {
        if Self.logsFrames { TransitionProbe.install() }
    }

    private func finishFrameLog(phase: String) {
        let turns = TransitionProbe.longTurns(from: frameLog.windowStart, frame: nominalFrame)
        let maxFPS = Int((1 / max(0.001, nominalFrame)).rounded())
        let vsyncs = renderClock?.stop() ?? []
        renderClock = nil
        let presented = presentProbe?.stop()
        presentProbe = nil
        let rendered = renderedFlight
        renderedFlight = false
        let retargets = renderRetargets
        renderRetargets = []
        let windowStart = frameLog.windowStart
        // Every main-thread interval, not only the first eight: a row read on the main thread's
        // clock over any window (`firstMs` below becomes the display's when the render server ran it).
        let mainIntervals = frameLog.intervals.map { ($0 * 10000).rounded() / 10 }
        guard var summary = frameLog.end(maxFPS: maxFPS, longTurns: turns, endPhase: phase) else { return }
        var extra: [String: Any] = ["renderServer": rendered, "mainMissed": summary.missed, "mainMissedWorstMs": summary.missedWorstMs,
                                    "mainInputMs": summary.inputMs, "mainFrames": summary.frames,
                                    "mainFirstMs": summary.firstMs, "mainNominalMs": summary.nominalMs,
                                    "mainIntervalsMs": mainIntervals,
                                    // The window's start (the input) on the media clock, beside the row's
                                    // `mediaEnd`/`wallEnd`: where it is in a screen recording of the run.
                                    "inputMedia": (windowStart * 1000).rounded() / 1000]
        if rendered, let committed = renderer?.committedAt {
            // The flight ran on the render server: its frames are the display's from the commit
            // that carried it to its settle, whatever the main thread's were.
            let r = RenderFrames(vsyncs: vsyncs.map { RenderFrames.Vsync(vsync: $0.vsync, target: $0.target) },
                                 committed: committed, input: windowStart, settled: CACurrentMediaTime(), retargets: retargets)
            summary.missed = r.missed
            summary.missedWorstMs = r.missedWorstMs
            summary.inputMs = r.inputMs
            summary.retargetMs = r.retargetMs
            summary.motionWorstMs = r.worstMs
            summary.motionOver16ms = r.over16
            summary.motionOver8ms = r.over8
            summary.firstMs = r.firstMs
            if r.nominalMs > 0 { summary.nominalMs = r.nominalMs }
            extra["renderFrames"] = r.frames
            extra["committedMs"] = ((committed - windowStart) * 10000).rounded() / 10
            extra["committedMedia"] = (committed * 1000).rounded() / 1000
            if let end = renderer?.motionEndAt { extra["motionEndMedia"] = (end * 1000).rounded() / 1000 }
        }
        if let presented {
            // The frames the render server composited, from the first moving frame (the commit
            // for a flight on the render server, else the input) to the settle.
            let from = rendered ? (renderer?.committedAt ?? windowStart) : windowStart
            let p = RenderFrames(vsyncs: presented.shown.map { RenderFrames.Vsync(vsync: $0, target: $0) },
                                 committed: from, input: windowStart, settled: CACurrentMediaTime())
            extra["presentFrames"] = p.frames
            extra["presentMissed"] = p.missed
            extra["presentMissedWorstMs"] = p.missedWorstMs
            extra["presentWorstMs"] = p.worstMs
            extra["presentInputMs"] = p.inputMs
            extra["presentUnstamped"] = presented.unstamped
        }
        TransitionProbe.write(summary, extra: extra)
    }

    /// Starts the logs of a zoom that begins now.
    private func beginFrameLog(toOverview: Bool, kind: String, input: Double?) {
        frameLog.begin(at: CACurrentMediaTime(), toOverview: toOverview, kind: kind, input: input)
        renderClock?.cancel()
        renderedFlight = false
        renderRetargets = []
        let clock = RenderFrameClock()
        clock.start()
        renderClock = clock
        _ = presentProbe?.stop()
        presentProbe = nil
        if PresentProbe.enabled {
            let window = UIApplication.shared.connectedScenes.lazy.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
            if let probe = PresentProbe.probe(in: window) {
                probe.start()
                presentProbe = probe
            }
        }
    }
    #endif

    private func mutate(_ change: (inout TabZoomState) -> Void) {
        let now = CACurrentMediaTime()
        // The zoom as the display shows it now: a turn starts from there, with its velocity.
        if flight != nil {
            syncFlight(at: now)
            // It ran out before this frame's tick: it lands first.
            if state.phase != .animating { landFlight() }
        }
        let synced = state
        let before = state.phase
        let targetBefore = state.target
        change(&state)
        if state.target == 0, targetBefore == 1, state.phase == .animating { onHeadingToPage?() }
        if state.target == 1, targetBefore == 0, state.phase == .animating, before != .page { onTurnedBackToOverview?() }
        let fromRest = state.phase == .animating && (before == .page || before == .overview || restarting)
        if UIAccessibility.isReduceMotionEnabled { departing = nil }
        if UIAccessibility.isReduceMotionEnabled, state.phase == .animating {
            // Before the cut: the screen as it is now is what dissolves (`ScreenDissolve`).
            onReducedMotionCut?()
            state.jump(toOverview: state.target == 1)
        }
        #if DEBUG
        if Self.logsFrames {
            if state.phase == .animating, before == .page || before == .overview || before == .interactive || restarting {
                let kind = startKind ?? (before == .interactive ? "release" : "tap")
                if frameLog.isRunning { finishFrameLog(phase: "aborted") }
                beginFrameLog(toOverview: state.target == 1, kind: kind, input: TransitionProbe.claimInput())
            } else if state.phase == .animating, before == .animating, state.target != targetBefore, frameLog.isRunning {
                // A reversal mid-flight: timed from its own input to the next frame.
                let input = TransitionProbe.claimInput() ?? now
                frameLog.retargeted(input: input)
                renderRetargets.append(input)
            } else if state.phase != .animating, frameLog.isRunning {
                // Settled from a call (a card tapped while the grid arrives ends it on arrival),
                // or a pinch grabbed it or it jumped (`aborted`: not a zoom that ran to its settle).
                finishFrameLog(phase: state.phase == .overview ? "overview" : state.phase == .page ? "page" : "aborted")
            }
        }
        startKind = nil
        #endif
        if state.phase == .animating {
            // A new flight when it starts or turns; a call that changed nothing keeps the one running.
            if fromRest || flight == nil || state != synced { fly(fromRest: fromRest, now: now) }
        } else {
            if flight != nil {
                flight = nil
                renderer?.end(state)
            }
            if state.phase == .interactive { renderer?.interactive(state) }
        }
        stepChrome(0)
        if UIAccessibility.isReduceMotionEnabled, state.phase != .animating {
            chrome.settle(onOverview: state.phase == .overview)
        }
        if state.phase == .animating || chrome.animating || departing != nil {
            startLink()
        } else {
            stopLink()
        }
        if state.phase != .animating || state.target != 1 { endsOnArrival = false }
        #if DEBUG
        if Self.logsFrames { TransitionProbe.zoomPhase = "\(state.phase)>\(state.target)" }
        #endif
        if state.phase != .animating, before != state.phase, state.phase == .page || state.phase == .overview { onSettle?(state.phase) }
    }

    /// Samples the flight from `state` and hands it to the render server. A flight from rest
    /// begins with the commit that carries it; a turn or a release begins now, from the frame on
    /// screen.
    private func fly(fromRest: Bool, now: Double) {
        flights += 1
        let f = ZoomFlight(id: flights, trajectory: ZoomTrajectory(from: state), begin: fromRest ? nil : now, fromRest: fromRest)
        guard f.trajectory.duration > 0 else {
            state = f.trajectory.end
            flight = nil
            renderer?.end(state)
            return
        }
        // Nothing takes it to the render server: the frame clock's first frame begins it, and the
        // views draw `state` on each.
        let rendered = renderer?.render(f) ?? false
        flight = f
        state = f.state(at: now)
        #if DEBUG
        if rendered { renderedFlight = true }
        #endif
    }

    /// `state` at media time `now` of the running flight.
    private func syncFlight(at now: Double) {
        guard var f = flight else { return }
        if f.begin == nil, let begin = renderer?.resolvedBegin(of: f) { f.begin = begin; flight = f }
        state = f.state(at: now)
    }

    /// The running flight is over (its time ran out, or it arrived and a tapped card ends it there).
    private func landFlight() {
        flight = nil
        renderer?.end(state)
        if state.phase != .animating || state.target != 1 { endsOnArrival = false }
        #if DEBUG
        if frameLog.isRunning { finishFrameLog(phase: state.phase == .overview ? "overview" : "page") }
        if Self.logsFrames { TransitionProbe.zoomPhase = "\(state.phase)>\(state.target)" }
        #endif
        onSettle?(state.phase)
    }

    private func stepChrome(_ dt: Double) {
        var c = chrome
        c.step(dt, progress: state.progress, headingToOverview: state.phase == .interactive || (state.headingToOverview && state.phase != .page),
               settledOnOverview: state.phase == .overview)
        if c != chrome { chrome = c }
    }

    private func startLink() {
        guard link == nil else { return }
        TabsKitMotion.started(self) { [weak self] in self?.link != nil }
        let l = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.fire(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        lastTimestamp = nil
    }

    private func stopLink() {
        TabsKitMotion.stopped(self)
        link?.invalidate()
        link = nil
        lastTimestamp = nil
    }

    private func tick(_ link: CADisplayLink) {
        // The frame this tick draws is shown at targetTimestamp: the flight is read at that time,
        // as the render server draws it then.
        let now = link.targetTimestamp
        let interval = lastTimestamp.map { now - $0 } ?? (link.targetTimestamp - link.timestamp)
        lastTimestamp = now
        #if DEBUG
        if frameLog.isRunning {
            nominalFrame = link.targetTimestamp - link.timestamp
            frameLog.frame(at: now, nominal: nominalFrame)
        }
        #endif
        stepDeparting(interval)
        if var f = flight {
            if f.begin == nil {
                if let begin = renderer?.resolvedBegin(of: f) {
                    // The render server began it with the commit that carried it.
                    f.begin = begin
                } else if renderer?.owns(f) != true {
                    // Nothing draws it there: this frame's vsync begins it.
                    f.begin = link.timestamp - ZoomFlight.headStart
                }
                // Else the commit carrying it has not ended yet (this tick came first in the tap's
                // turn): it holds at its start until the render server's begin is known, so the
                // main thread's channels never run ahead of the page and land it early.
                flight = f
            }
            #if DEBUG
            if frameLog.isRunning { frameLog.moved() }
            #endif
            let t = f.elapsed(at: now)
            if endsOnArrival, let arrival = f.trajectory.arrival, t >= arrival {
                var s = f.trajectory.state(at: arrival)
                _ = s.settleIfArrivedAtOverview()
                state = s
            } else {
                state = f.trajectory.state(at: t)
            }
            stepChrome(interval)
            if state.phase != .animating { landFlight() }
        } else {
            stepChrome(interval)
        }
        if state.phase != .animating, !chrome.animating, departing == nil { stopLink() }
    }

    /// The cut-short flight's next frame; gone once it is on its card.
    private func stepDeparting(_ dt: Double) {
        guard var d = departing else { return }
        d.step(dt, realTime: true)
        departing = d.phase == .animating && !d.arrivedAtOverview ? d : nil
    }
}


/// CADisplayLink retains its target; this breaks the cycle.
@MainActor
private final class DisplayLinkProxy: NSObject {
    let handler: @MainActor (CADisplayLink) -> Void
    init(_ handler: @escaping @MainActor (CADisplayLink) -> Void) { self.handler = handler }
    @objc func fire(_ link: CADisplayLink) { handler(link) }
}
#endif

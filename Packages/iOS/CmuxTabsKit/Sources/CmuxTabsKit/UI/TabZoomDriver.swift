#if os(iOS)
import Observation
import QuartzCore
import UIKit

/// Runs `TabZoomState` on the display's frame clock. Views read `state`
/// (progress drives every frame of the zoom); actions mutate it through the
/// methods below, which retarget the running spring instead of queueing.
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

    /// A zoom from rest (the tabs button, Done, a card, (+)) takes its first step in the call that
    /// starts it: the change (the grid shown, the zoom rect, a card standing in for its page) and the
    /// first frame of motion reach the screen in one commit, at the first display frame after the
    /// tap. It used to hold that frame still and move on the next (`ZoomStartHold`): the first
    /// motion came 33 to 50 ms after the tap at 60 Hz, two frames or more, whatever the frames
    /// cost. The frames now cost little (`ZoomCourse`, `OverviewInputs`), so none is held.
    @ObservationIgnored private var frameDuration = 1.0 / 60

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
    /// The zoom's first step was taken in the call that started it (`frameDuration`): the next
    /// frame logs when that commit reached the screen.
    @ObservationIgnored private var movedInCall = false
    @ObservationIgnored private var movedAt = 0.0

    init() {
        if Self.logsFrames { TransitionProbe.install() }
    }

    private func finishFrameLog(phase: String) {
        let turns = TransitionProbe.longTurns(from: frameLog.windowStart, frame: nominalFrame)
        let windowStart = frameLog.windowStart
        if let summary = frameLog.end(maxFPS: Int((1 / max(0.001, nominalFrame)).rounded()), longTurns: turns, endPhase: phase) {
            // The window's start (the input) on the media clock: where the row is in a recording.
            TransitionProbe.write(summary, extra: ["inputMedia": (windowStart * 1000).rounded() / 1000])
        }
    }
    #endif

    private func mutate(_ change: (inout TabZoomState) -> Void) {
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
                frameLog.begin(at: CACurrentMediaTime(), toOverview: state.target == 1, kind: kind, input: TransitionProbe.claimInput())
            } else if state.phase == .animating, before == .animating, state.target != targetBefore, frameLog.isRunning {
                // A reversal mid-flight: timed from its own input to the next frame.
                frameLog.retargeted(input: TransitionProbe.claimInput() ?? CACurrentMediaTime())
            } else if state.phase != .animating, frameLog.isRunning {
                // Settled from a call (a card tapped while the grid arrives ends it on arrival),
                // or a pinch grabbed it or it jumped (`aborted`: not a zoom that ran to its settle).
                finishFrameLog(phase: state.phase == .overview ? "overview" : state.phase == .page ? "page" : "aborted")
            }
        }
        startKind = nil
        #endif
        if fromRest, state.phase == .animating {
            state.step(min(frameDuration, 1.0 / 60))
            #if DEBUG
            movedInCall = frameLog.isRunning
            movedAt = CACurrentMediaTime()
            #endif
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
        // Step to the time this frame will be shown (targetTimestamp) so the
        // first frame after a tap already moves.
        let now = link.targetTimestamp
        let interval = lastTimestamp.map { now - $0 } ?? (link.targetTimestamp - link.timestamp)
        lastTimestamp = now
        frameDuration = link.targetTimestamp - link.timestamp
        #if DEBUG
        if frameLog.isRunning {
            nominalFrame = frameDuration
            if movedInCall {
                // The call's commit (the change and the first step) is on screen at this frame's
                // vsync when the turn that made it ended in time for it, else with this frame's.
                movedInCall = false
                let shown = TransitionInputs.shown(committed: max(TransitionProbe.inputs.lastTurnEnd ?? now, movedAt), vsync: link.timestamp, next: now)
                frameLog.frame(at: shown, nominal: nominalFrame)
                frameLog.moved()
            }
            frameLog.frame(at: now, nominal: nominalFrame)
        }
        #endif
        stepDeparting(interval)
        let wasAnimating = state.phase == .animating
        let dt = interval
        #if DEBUG
        if wasAnimating, frameLog.isRunning { frameLog.moved() }
        #endif
        var settled = wasAnimating && state.step(dt)
        if endsOnArrival, wasAnimating, !settled, state.settleIfArrivedAtOverview() { settled = true }
        if state.phase != .animating || state.target != 1 { endsOnArrival = false }
        stepChrome(dt)
        if wasAnimating, settled || state.phase != .animating {
            #if DEBUG
            if frameLog.isRunning { finishFrameLog(phase: state.phase == .overview ? "overview" : "page") }
            if Self.logsFrames { TransitionProbe.zoomPhase = "\(state.phase)>\(state.target)" }
            #endif
            onSettle?(state.phase)
        }
        if state.phase != .animating, !chrome.animating, departing == nil { stopLink() }
    }

    /// The cut-short flight's next frame; gone once it is on its card.
    private func stepDeparting(_ dt: Double) {
        guard var d = departing else { return }
        d.step(dt)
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

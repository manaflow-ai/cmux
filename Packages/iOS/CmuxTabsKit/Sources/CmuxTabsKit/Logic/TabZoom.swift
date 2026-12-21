import CoreGraphics
import Foundation

/// A damped spring in SwiftUI's `spring(response:dampingFraction:)` terms.
struct ZoomSpring: Equatable, Sendable {
    var response: Double
    var damping: Double
    /// Velocity toward the target when the spring starts from rest
    /// (progress/s; Safari's close starts fast).
    var launch: Double = 0

    // Constants fitted to Mobile Safari device recordings with real frame
    // timestamps (cmux-next ios-next/reference/validation/browser-springs-verify.md).
    /// Page to card (tabs button): 0.369 / 0.873, four events agree.
    static let toOverview = ZoomSpring(response: 0.37, damping: 0.875)
    /// Card to page (Done, a card), from rest: simulator Safari's mean
    /// crossings are t50 95 ms and t90 227 ms (3 runs, tabs-parity-audit
    /// 1a), which this spring gives (0.39 / 0.99 was 17–22 ms late,
    /// cmux-next re-audit 2); its first frame moves about 8 pt (Safari 7–11).
    static let toPage = ZoomSpring(response: 0.356, damping: 0.99)
    /// (+) New Tab: Safari's page edge, from where it passes 385 pt (0.7
    /// scale start), reaches 395 / 398 / 400 / 401.3 pt 48 / 80 / 130 /
    /// 182 ms later (cmux-next tabs-parity-reaudit-2 D5). With 10 progress/s at the
    /// start this spring gives 53 / 86 / 125 / 184 ms; 0.34 / 0.97 gave 57 /
    /// 91 / 131 / 189 and rendered a frame later still.
    static let newTab = ZoomSpring(response: 0.27, damping: 1.03, launch: 10)
    /// The fresh start page after the last tab closed: Safari turns the lone
    /// card into the start page in its own slot (0.665 of the width) and
    /// zooms it to full screen, at rest about 500 ms later; its page edge
    /// fits 0.375 / 0.98 from rest within 1.5 pt (`saf-last-page.csv`,
    /// tabs-parity-reaudit-2 D2).
    static let afterLastClose = ZoomSpring(response: 0.375, damping: 0.98)
    /// After a reversal Safari follows the destination's spring (toward the
    /// page 0.308–0.331 / 1.03–1.04, toward the grid 0.346–0.369 /
    /// 0.84–0.875). Ours keeps the zoom's position and velocity there.
    static let reversalToPage = ZoomSpring(response: 0.32, damping: 1.03)
    static let reversalToOverview = ZoomSpring(response: 0.36, damping: 0.86)
    /// After a pinch is released (no reference recording).
    static let release = ZoomSpring(response: 0.36, damping: 0.9)
}

/// Where a new tab's page grows from: centred on the screen at `scale`,
/// over the blurring grid (Safari does not grow it from its grid slot).
struct NewTabZoom: Equatable, Sendable {
    var scale: CGFloat
    var spring: ZoomSpring
    /// The page starts blurred and sharpens (Safari's (+); the page after
    /// the last tab closed is sharp throughout).
    var blurs = true
    /// Grow from the lone card's slot in the grid instead of the centred
    /// `scale` rect (the page after the last tab closed).
    var fromLoneSlot = false
    /// (+): Safari's start page shows first at about 0.6–0.77 of the screen.
    static let plus = NewTabZoom(scale: 0.7, spring: .newTab)
    /// The last tab closed: a fresh start page from the lone card's slot, sharp.
    static let lastTabClosed = NewTabZoom(scale: 2.0 / 3, spring: .afterLastClose, blurs: false, fromLoneSlot: true)

    func rect(in full: CGRect) -> CGRect {
        let w = full.width * scale, h = full.height * scale
        return CGRect(x: full.midX - w / 2, y: full.midY - h / 2, width: w, height: h)
    }
}

/// The zoom between its frames: its phase, where it heads and its motion, without the progress
/// that changes on every frame. The tabs screen's body reads this (`TabZoomDriver.course`), never
/// the whole `TabZoomState`: it is set only when one of these changes, so a frame of the zoom
/// re-runs only the views that draw the frame, not the screen and everything in it.
struct ZoomCourse: Equatable, Sendable {
    var phase: TabZoomState.Phase
    var headingToOverview: Bool
    var motion: TabTransitionVariant

    init(_ state: TabZoomState) {
        phase = state.phase
        headingToOverview = state.headingToOverview
        motion = state.motion
    }

    var gridInteractive: Bool { phase == .overview }
    var pageInteractive: Bool { phase == .page }
    var showsOverview: Bool { phase != .page }
}

/// The page <-> tab overview transition as one progress value driven by an
/// interruptible spring: 0 is the full page, 1 is the tab's card in the grid.
/// Every entry point (tabs button, Done, card tap, new tab, pinch) moves the
/// same value, so a transition can be reversed or grabbed at any point and
/// the UI's interactive state is derived from it, never from flags that an
/// animation completion has to clear.
struct TabZoomState: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        /// Settled on the full page.
        case page
        /// Settled on the grid.
        case overview
        /// Spring running toward `target`.
        case animating
        /// A pinch drives `progress` directly.
        case interactive
    }

    /// Settled when within this distance of the target, moving slower than `restVelocity`.
    /// Settling snaps progress to the target: 0.0003 of the travel is under
    /// a quarter point on a full-screen page, so the snap does not show
    /// (0.001 left up to 0.7 pt for the settle frame to jump).
    static let restDistance = 0.0003
    static let restVelocity = 0.01

    private(set) var progress: Double = 0
    /// Progress per second.
    private(set) var velocity: Double = 0
    /// Free translation of the zooming rect away from its page<->card path
    /// (points). A pinch moves it with the fingers; it springs back to zero
    /// with the same spring as `progress`. Taps never set it.
    private(set) var offset: CGVector = .zero
    /// Points per second.
    private(set) var offsetVelocity: CGVector = .zero
    private(set) var target: Double = 0
    private(set) var spring: ZoomSpring = .toPage
    /// When set, the transition replays Safari's own curve (from `curveFrom`
    /// to `target`) instead of integrating `spring`.
    private(set) var curve: SafariCurve?
    private var curveFrom: Double = 0
    private var curveTime: Double = 0
    private var curveFirstFrame = false
    /// Frames after the first that step at most one 60 Hz frame: the frames
    /// after the one that builds the grid are long too, and stepping their
    /// full length put the swipe up 17 ms ahead of Safari at t50.
    private var curveWarmup = 0
    private(set) var phase: Phase = .page
    /// The transition's springs and whether taps replay Safari's curves.
    var motion: TabTransitionVariant = .safari

    init(overview: Bool = false, motion: TabTransitionVariant = .safari) {
        progress = overview ? 1 : 0
        target = progress
        phase = overview ? .overview : .page
        self.motion = motion
    }

    /// The grid takes taps only when it is settled.
    var gridInteractive: Bool { phase == .overview }
    /// The live page takes input only when it is settled.
    var pageInteractive: Bool { phase == .page }
    /// Moving or heading to (or showing) the grid.
    var showsOverview: Bool { phase != .page }
    var headingToOverview: Bool { target == 1 }

    /// Tabs button / Done: go to `overview`, reversing a running transition
    /// from where it is.
    ///
    /// A reversal retargets: the zoom keeps its position and its velocity
    /// (a replayed curve's too) and the new target's spring carries it from
    /// there, so the frame after the tap continues the frame before it. It
    /// used to jump 10–20 pt toward the new target and restart from rest
    /// (Safari's recording), a visible shift and a velocity step (Leo,
    /// 2026-11-25: "things shift, things lag").
    mutating func go(toOverview: Bool) {
        let newTarget: Double = toOverview ? 1 : 0
        switch phase {
        case .page where !toOverview, .overview where toOverview:
            return
        case .animating where newTarget == target:
            return
        case .animating:
            animate(to: newTarget, spring: toOverview ? motion.retargetToOverview : motion.retargetToPage, keepVelocity: 1)
        case .interactive:
            animate(to: newTarget, spring: motion.release, keepVelocity: 1)
        case .page, .overview:
            // Safari's own zoom out (tabs button) and zoom in (a card, Done).
            animate(to: newTarget, spring: toOverview ? motion.toOverview : motion.toPage, keepVelocity: 0)
            if motion.replaysSafariCurve { play(toOverview ? .zoomOut : .zoomIn) }
        }
    }

    /// (+) on the settled grid: the new tab's start page grows from its slot
    /// on the `newTab` spring, at once (it does not wait for the host).
    /// Anywhere else this is an ordinary `go(toOverview: false)`.
    mutating func openNewTab(spring: ZoomSpring = .newTab) {
        guard phase == .overview else { go(toOverview: false); return }
        animate(to: 0, spring: spring, keepVelocity: 0)
        velocity = -spring.launch
        if spring == .afterLastClose { play(.lastTab) }
    }

    /// Replays `c` from the current progress to the target (Safari's curve).
    mutating func play(_ c: SafariCurve, from time: Double = 0) {
        guard phase == .animating else { return }
        curve = c
        curveFrom = time > 0 ? (target == 1 ? 0 : 1) : progress
        curveTime = time
        curveFirstFrame = true
        curveWarmup = 2
    }

    mutating func animate(to target: Double, spring: ZoomSpring, keepVelocity: Double) {
        curve = nil
        self.target = target
        self.spring = spring
        velocity *= keepVelocity
        offsetVelocity = CGVector(dx: offsetVelocity.dx * keepVelocity, dy: offsetVelocity.dy * keepVelocity)
        phase = .animating
        if isAtRest { settle() }
    }

    // MARK: Pinch

    /// Grabs the current presentation (progress, offset) wherever it is,
    /// including mid-spring; tracking continues from there with no jump.
    mutating func beginInteraction() {
        curve = nil
        phase = .interactive
        velocity = 0
        offsetVelocity = .zero
    }

    /// `progress` may leave 0...1 a little (rubber band); `velocity` is progress/s.
    mutating func updateInteraction(progress: Double, velocity: Double) {
        guard phase == .interactive else { return }
        self.progress = min(1.08, max(-0.08, progress))
        self.velocity = velocity
    }

    /// Pinch tracking: progress and free translation set directly every
    /// event (no filtering), with their current velocities for the release.
    mutating func updateInteraction(progress: Double, offset: CGVector, velocity: Double, offsetVelocity: CGVector) {
        guard phase == .interactive else { return }
        self.progress = progress
        self.offset = offset
        self.velocity = velocity
        self.offsetVelocity = offsetVelocity
    }

    /// Releases a pinch toward `toOverview`, keeping every velocity component
    /// (no discontinuity), and springs progress and translation from there.
    mutating func release(toOverview: Bool) {
        guard phase == .interactive else { return }
        animate(to: toOverview ? 1 : 0, spring: motion.release, keepVelocity: 1)
    }

    /// Completes toward the grid past half way or when moving toward it fast
    /// enough, else springs back. Returns whether it goes to the grid.
    @discardableResult
    mutating func endInteraction(velocity: Double, startedFromOverview: Bool) -> Bool {
        guard phase == .interactive else { return target == 1 }
        self.velocity = velocity
        let projected = progress + velocity * 0.15
        let toOverview: Bool
        if abs(velocity) > 1.2 { toOverview = velocity > 0 } else { toOverview = projected > 0.5 }
        _ = startedFromOverview
        animate(to: toOverview ? 1 : 0, spring: motion.release, keepVelocity: 1)
        return toOverview
    }

    /// Ends an interaction or transition without animating (tab closed, reset).
    mutating func jump(toOverview: Bool) {
        progress = toOverview ? 1 : 0
        target = progress
        velocity = 0
        offset = .zero
        offsetVelocity = .zero
        phase = toOverview ? .overview : .page
    }

    // MARK: Integration

    private var isAtRest: Bool {
        abs(progress - target) < Self.restDistance && abs(velocity) < Self.restVelocity
            && abs(offset.dx) < 0.25 && abs(offset.dy) < 0.25
            && abs(offsetVelocity.dx) < 2 && abs(offsetVelocity.dy) < 2
    }

    /// The flight at one of its sampled moments (`ZoomTrajectory.state(at:)`): where it is and how
    /// fast it moves, still heading to `target` on `spring`. A replayed curve's own clock is not
    /// kept: what follows from here is a retarget (`go`, `release`, `beginInteraction`), which
    /// leaves the curve for a spring that keeps this position and velocity.
    mutating func resume(progress: Double, velocity: Double, offset: CGVector, offsetVelocity: CGVector) {
        guard phase == .animating else { return }
        curve = nil
        self.progress = progress
        self.velocity = velocity
        self.offset = offset
        self.offsetVelocity = offsetVelocity
    }

    /// Settles where it heads now (a flight cut at its longest, `ZoomTrajectory.maxDuration`).
    mutating func settleNow() {
        curve = nil
        settle()
    }

    private mutating func settle() {
        progress = target
        velocity = 0
        offset = .zero
        offsetVelocity = .zero
        phase = target == 1 ? .overview : .page
    }

    /// The page counts as on its card within this much of the way: 2 pt of an iPhone page's
    /// width. Safari's zoom out is there 0.27 s after it starts moving and spends 0.35 s more
    /// on a settling tail the eye does not follow (`SafariCurve.zoomOut`).
    static let arrivedDistance = 0.01

    /// Heading to the grid and as good as there.
    var arrivedAtOverview: Bool {
        phase == .animating && target == 1 && abs(1 - progress) <= Self.arrivedDistance
            && abs(offset.dx) < 2 && abs(offset.dy) < 2
    }

    /// Ends a zoom that has arrived on the grid where it is, leaving out the settling tail: a
    /// card tapped while the grid arrives opens from here (Safari opens it at once) instead of
    /// waiting out the tail, up to 0.35 s. True when it settled.
    @discardableResult
    mutating func settleIfArrivedAtOverview() -> Bool {
        guard arrivedAtOverview else { return false }
        curve = nil
        settle()
        return true
    }

    /// Advances the spring by `dt` seconds. Returns true when it settled in this step.
    ///
    /// `realTime`: the curve's clock is the time passed, with no frame-length correction. The
    /// main thread's frames (`curveFirstFrame`, `curveWarmup`) cap the first steps of a replayed
    /// curve at a 60 Hz frame because the frames that build the grid were long; a flight sampled
    /// ahead for the render server (`ZoomTrajectory`) has no such frames.
    @discardableResult
    mutating func step(_ dt: Double, realTime: Bool = false) -> Bool {
        guard phase == .animating, dt > 0 else { return false }
        if let c = curve {
            if realTime {
                curveTime += dt
            } else if curveFirstFrame {
                // The first frame of a curve advances one 60 Hz frame however long
                // the frame that started it took (it built the grid).
                curveTime += 1.0 / 60
            } else if curveWarmup > 0 {
                curveWarmup -= 1
                curveTime += min(dt, 1.0 / 60)
            } else {
                curveTime += dt
            }
            curveFirstFrame = false
            let p = c.value(at: curveTime)
            let next = curveFrom + (target - curveFrom) * p
            velocity = (next - progress) / dt
            progress = next
            if curveTime >= c.duration {
                curve = nil
                settle()
                return true
            }
            return false
        }
        let w = 2 * Double.pi / spring.response
        // Semi-implicit Euler in small substeps (stable for any frame time).
        var remaining = min(dt, 0.1)
        while remaining > 0 {
            let h = min(remaining, 1.0 / 600)
            let x = progress - target
            let a = -w * w * x - 2 * spring.damping * w * velocity
            velocity += a * h
            progress += velocity * h
            let ax = -w * w * offset.dx - 2 * spring.damping * w * offsetVelocity.dx
            let ay = -w * w * offset.dy - 2 * spring.damping * w * offsetVelocity.dy
            offsetVelocity.dx += ax * h
            offsetVelocity.dy += ay * h
            offset.dx += offsetVelocity.dx * h
            offset.dy += offsetVelocity.dy * h
            remaining -= h
        }
        if isAtRest {
            settle()
            return true
        }
        return false
    }
}

/// Maps the zoom state to the zooming rect: the page<->card path at
/// `progress` (each edge interpolated, so the aspect goes from the screen's
/// to the card's) plus the free `offset`.
struct ZoomRectPath: Equatable, Sendable {
    var full: CGRect
    var card: CGRect

    func rect(progress p: Double, offset: CGVector = .zero) -> CGRect {
        let t = CGFloat(p)
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        return CGRect(x: lerp(full.minX, card.minX) + offset.dx, y: lerp(full.minY, card.minY) + offset.dy,
                      width: lerp(full.width, card.width), height: lerp(full.height, card.height))
    }

    /// Progress at which the rect is `width` wide (linear in width).
    func progress(forWidth width: CGFloat) -> Double {
        let span = full.width - card.width
        return span == 0 ? 0 : Double((full.width - width) / span)
    }
}

/// 1:1 pinch tracking. At the start it takes the zooming rect as presented
/// and the fingers' centroid; afterwards the rect's width is the start width
/// times the pinch scale (rubber-banded past the card and past the full
/// page) and the point of the page that was under the centroid stays under
/// the centroid.
struct PinchTracker: Equatable, Sendable {
    let startRect: CGRect
    let startCentroid: CGPoint
    /// Rubber-band room in progress units beyond the card and beyond the page.
    static let bandBeyondCard = 0.35
    static let bandBeyondPage = 0.12

    init(startRect: CGRect, startCentroid: CGPoint) {
        self.startRect = startRect
        self.startCentroid = startCentroid
    }

    /// UIScrollView-style rubber band: past the limit the value moves with
    /// diminishing returns, never more than `dimension` beyond it.
    static func rubberBand(_ overshoot: Double, dimension: Double) -> Double {
        guard overshoot > 0, dimension > 0 else { return overshoot }
        return (1 - 1 / (overshoot * 0.55 / dimension + 1)) * dimension
    }

    /// Where the anchor sits inside the rect, as a fraction of its size.
    var anchor: CGPoint {
        CGPoint(x: startRect.width > 0 ? (startCentroid.x - startRect.minX) / startRect.width : 0.5,
                y: startRect.height > 0 ? (startCentroid.y - startRect.minY) / startRect.height : 0.5)
    }

    /// Progress (rubber-banded) and free offset for the fingers at `scale`
    /// (relative to the start) and `centroid`.
    func state(scale: CGFloat, centroid: CGPoint, path: ZoomRectPath) -> (progress: Double, offset: CGVector) {
        let raw = path.progress(forWidth: startRect.width * scale)
        let p: Double
        if raw > 1 {
            p = 1 + Self.rubberBand(raw - 1, dimension: Self.bandBeyondCard)
        } else if raw < 0 {
            p = -Self.rubberBand(-raw, dimension: Self.bandBeyondPage)
        } else {
            p = raw
        }
        let onPath = path.rect(progress: p)
        let a = anchor
        let origin = CGPoint(x: centroid.x - a.x * onPath.width, y: centroid.y - a.y * onPath.height)
        return (p, CGVector(dx: origin.x - onPath.minX, dy: origin.y - onPath.minY))
    }

    /// Release decision from the projected (velocity-carried) state: to the
    /// grid when the page would shrink below 75 % of its width, or when it
    /// moves inward fast; from the grid, to the page when the card would grow
    /// past a quarter of the way.
    static func releaseToOverview(progress p: Double, velocity v: Double, startedFromOverview: Bool, path: ZoomRectPath) -> Bool {
        let projected = p + v * 0.2
        if abs(v) > 2.5 { return v > 0 }
        if startedFromOverview { return projected > 0.75 }
        let widthRatio = path.rect(progress: projected).width / max(1, path.full.width)
        return widthRatio < 0.75
    }
}

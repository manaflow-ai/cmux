#if os(iOS)
import CmuxMobileSupport
import UIKit

/// Pull to refresh for a list whose screen has the pull-down search drawer
/// (`cmuxMobilePullDownSearch`), drawn in the list under the search field.
///
/// Why not `UIRefreshControl`: when a list is its screen's content scroll view
/// and the navigation bar's search drawer can collapse, UIKit moves the refresh
/// control into the navigation bar, between the title and the drawer. With an
/// inline title the drawer stays put while the list is pulled, so the control
/// is drawn behind the search field; when the refresh starts the bar moves the
/// field down 60 pt in one frame, and when it ends the field and then the rows
/// jump back up (measured per frame on iOS 26.5 and 27 simulators,
/// cmux-next-ios/verify/pull-to-refresh.md). Neither assigning the control as a
/// plain subview nor switching the drawer's collapsing at the top keeps it in
/// the list. Mail gets the native control's graceful pull because its title is
/// large and its search sits in the bottom toolbar; these lists have an inline
/// title over a pull-down search.
///
/// So this control does in the list what `UIRefreshControl` does in one, number
/// for number: 8 ticks that fill in clockwise as the list is pulled, a refresh at
/// 186 pt of pull, and a 60 pt slot above the rows while it runs. When the finger
/// lifts, the rows spring back to rest under the turning wheel (never under it:
/// the wheel sits in the slot, half its height above the first row), and when the
/// refresh ends the slot closes with the rows and the wheel moving up together
/// while the wheel shrinks away (Aziz, 2026-12-05, comparing it with Mail: "the
/// duration over their refresh is graceful even without new content", and "our
/// pull to refresh spinner overlays over the first list row"). The control's
/// 2026-12-03 version opened no slot, so the rows sprang back to their top under
/// the wheel and it turned over the first row.
///
/// Its timing is Mail's, measured frame by frame on Aziz's recording of 2026-12-05
/// (iOS 27, 60 fps, two refreshes): the rows spring into the slot (90% of the way in
/// about 0.26 s), rest there under the turning wheel, and the slot starts to close
/// 0.67 and 0.70 s after the finger lifted, then closes in 0.28 s, easing in and out.
/// So the refresh ends no sooner than ``holdAfterLift`` after the lift, however soon
/// the read answers. A read that takes longer holds the wheel until it answers, but never
/// past ``longestHoldAfterLift``: then the wheel goes and the read carries on behind the
/// rows (Mail closes its wheel on time and goes on with "Checking for Mail…" in its
/// subtitle; these screens' status lives in their top toast, and a pull shows only its
/// wheel, #74996). Without that bound a read that never answered (a Mac whose list did
/// not come back) kept the wheel turning in its slot for good (Aziz's iPhone, 2026-12-05:
/// "it also gets stuck on spinning every time"). A refresh that ends while the finger
/// still holds the list shows nothing more, and the list springs back to its top when the
/// finger lifts, as UIKit's does.
///
/// The pull arms with a light impact, as `UIRefreshControl`'s does, and the wheel turns
/// for at least ``RefreshPacer/minimumVisible`` even when the reload answers at once
/// (Aziz, 2026-12-04). VoiceOver's three-finger scroll refreshes with no haptic, as the
/// system's control does (its haptic belongs to the pull); the rows move down to show
/// the wheel, as they do for `UIRefreshControl.beginRefreshing()`.
///
/// The wheel is all it draws, as the system's: nothing behind it (Aziz's recording,
/// 2026-12-03: "a weird glass circle background somewhere behind the spinner"). One
/// pull starts one refresh.
@MainActor
public final class ListPullToRefresh {
    /// Pull past the list's top that starts a refresh.
    public nonisolated static let triggerDistance: CGFloat = 186
    /// The room above the rows while a refresh runs, as `UIRefreshControl`'s: the wheel turns
    /// in its middle, so its 30 pt of ticks keep 15 pt clear of the first row.
    public nonisolated static let slotHeight: CGFloat = 60
    /// The least a refresh runs after the finger lifts: Mail's, measured on Aziz's recording of
    /// 2026-12-05 (0.67 and 0.70 s from the lift to the slot starting to close).
    public nonisolated static let holdAfterLift: Duration = .milliseconds(700)
    /// The most a refresh shows after the finger lifts, however long its read takes: the wheel goes
    /// and the slot closes then, the read carrying on unseen. Not a geometric condition: a deadline,
    /// so nothing the list or the read does can keep the wheel turning.
    public nonisolated static let longestHoldAfterLift: Duration = .milliseconds(2000)
    /// How long the slot takes to close (Mail's, the same recording: 17 frames at 60 fps, slow at
    /// both ends).
    nonisolated static let closeDuration: CFTimeInterval = 0.28
    /// The spring that brings the rows to rest in the slot when the finger lifts: critically damped,
    /// as UIScrollView's bounce, at Mail's pace (90% of the way in about 0.26 s, within a point by
    /// about 0.5 s).
    nonisolated static let settleOmega: Double = 15

    /// What a pull shows, from how far the list is pulled past its top.
    public struct Pull: Equatable, Sendable {
        /// Ticks shown, 0 to 8.
        public var ticks: Int
        /// Pulled far enough to start a refresh.
        public var triggers: Bool

        public init(distance: CGFloat) {
            // The first tick shows once there is room for it; all 8 show a little before the refresh starts.
            let start: CGFloat = 12
            let full = ListPullToRefresh.triggerDistance - 36
            let fraction = min(max((distance - start) / (full - start), 0), 1)
            ticks = distance <= start ? 0 : max(1, Int((fraction * 8).rounded(.up)))
            triggers = distance >= ListPullToRefresh.triggerDistance
        }
    }

    private weak var scrollView: UIScrollView?
    private let action: () async -> Void
    private let pacer: RefreshPacer
    private let hold: Duration
    private let longest: Duration
    /// Tests: called where the arm haptic plays, instead of playing it.
    private let armed: (@MainActor () -> Void)?
    /// Readied as a pull starts, so the arm haptic plays on the frame the pull arms.
    private var armHaptic: UIImpactFeedbackGenerator?
    private let indicator = ListRefreshIndicator()
    private let panTarget = PanTarget()
    public private(set) var isRefreshing = false
    /// Called as the wheel starts (`true`, the pull arms) and as it ends (`false`): when the work is
    /// done, or at ``longestHoldAfterLift`` while the work carries on. A screen whose own status waits
    /// while the wheel shows (Home's connection toast, #74996) reads this, not its work, so it speaks
    /// again once the wheel has gone.
    public var onRefreshingChanged: (@MainActor (Bool) -> Void)?
    /// This pull already started its refresh: no ticks and no second refresh until the finger
    /// lifts or the list is back at its top (a refresh that ended under a held finger started
    /// another one at once, the wheel restarting in place).
    private var awaitsRelease = false
    /// The inset this control adds above the rows: the slot, 0 to `slotHeight`.
    private(set) var held: CGFloat = 0
    /// The refresh's work (and the pacer's minimum) is done; it ends once the rows have rested.
    private var workDone = false
    /// When the finger let go of the list during this refresh (or VoiceOver started it).
    private var liftedAt: CFTimeInterval?
    private var endWait: Task<Void, Never>?
    /// Ends the refresh ``longestHoldAfterLift`` after the lift, whatever is still out.
    private var deadline: Task<Void, Never>?
    /// Counts refreshes: a read that answers after its refresh was ended by the deadline ends nothing
    /// newer.
    private var turn = 0
    private var motion: Motion?
    private var link: CADisplayLink?
    #if DEBUG
    private var watch: CADisplayLink?
    private var turnStarted: CFTimeInterval = 0
    /// The trace's last list top without the slot, and how many outside moves it has noted this turn.
    private var tracedTop: CGFloat = 0
    private var tracedMoves = 0
    private var tracedTops = 0
    #endif

    public convenience init(scrollView: UIScrollView, action: @escaping () async -> Void) {
        self.init(scrollView: scrollView, pacer: RefreshPacer(), armed: nil, action: action)
    }

    /// `pacer` paces each refresh; `armed`, when given, is called instead of the arm haptic (tests);
    /// `hold` is ``holdAfterLift`` and `longest` ``longestHoldAfterLift`` (tests shorten them).
    init(scrollView: UIScrollView, pacer: RefreshPacer, armed: (@MainActor () -> Void)?,
         hold: Duration = ListPullToRefresh.holdAfterLift, longest: Duration = ListPullToRefresh.longestHoldAfterLift,
         action: @escaping () async -> Void) {
        self.scrollView = scrollView
        self.pacer = pacer
        self.action = action
        self.armed = armed
        self.hold = hold
        self.longest = max(longest, hold)
        indicator.isHidden = true
        scrollView.insertSubview(indicator, at: 0)
        panTarget.owner = self
        // After UIScrollView's own target (added first): the finger's lift has started its bounce.
        scrollView.panGestureRecognizer.addTarget(panTarget, action: #selector(PanTarget.panned(_:)))
    }

    /// Removes the indicator and the slot (the list lost its refresh).
    public func detach() {
        stopMotion()
        endWait?.cancel()
        endWait = nil
        deadline?.cancel()
        deadline = nil
        if let scrollView {
            scrollView.panGestureRecognizer.removeTarget(panTarget, action: #selector(PanTarget.panned(_:)))
            if held != 0 { setHeld(0, in: scrollView, pinToTop: false) }
        }
        held = 0
        indicator.removeFromSuperview()
        armHaptic = nil
        // A wheel that goes with its list never turns again: whoever follows it hears so.
        if isRefreshing {
            isRefreshing = false
            onRefreshingChanged?(false)
        }
        #if DEBUG
        stopWatching()
        #endif
    }

    /// The arm haptic: a light impact, the style `UIRefreshControl` plays as its pull arms (its
    /// content view holds a `UIImpactFeedbackGenerator`, iOS 27). Off with the app's Haptic Feedback
    /// setting and in Low Power Mode, as every haptic of the app.
    private func playArmHaptic(_ scrollView: UIScrollView) {
        if let armed { return armed() }
        guard CmuxMobileTheme.standard.haptics.isEnabled else { return }
        (armHaptic ?? UIImpactFeedbackGenerator(style: .light, view: scrollView)).impactOccurred()
        RefreshLedger.armed()
    }

    /// How far the rows' top is under the search field (negative: scrolled into the rows). The
    /// slot counts: resting in it, the rows are `slotHeight` under the field.
    private func distance(_ scrollView: UIScrollView) -> CGFloat {
        -(scrollView.contentOffset.y + scrollView.adjustedContentInset.top - held)
    }

    /// Call from `scrollViewDidScroll` and `scrollViewDidChangeAdjustedContentInset`
    /// (the search drawer opening moves the gap's top).
    public func scrolled() {
        guard let scrollView else { return }
        let distance = distance(scrollView)
        #if DEBUG
        traceScroll(scrollView)
        #endif
        // A new pull starts once the finger lets go or brings the list back to its top.
        if !scrollView.isDragging || distance <= 0 {
            awaitsRelease = false
            armHaptic = nil
        }
        if !isRefreshing {
            let pull = Pull(distance: distance)
            let ticks = awaitsRelease ? 0 : pull.ticks
            indicator.showTicks(scrollView.isDragging ? ticks : min(ticks, indicator.shownTicks))
            if scrollView.isDragging, !awaitsRelease, ticks > 0, armHaptic == nil, armed == nil,
               CmuxMobileTheme.standard.haptics.isEnabled {
                armHaptic = UIImpactFeedbackGenerator(style: .light, view: scrollView)
                armHaptic?.prepare()
            }
            if scrollView.isDragging, !awaitsRelease, pull.triggers { begin(pulled: true) }
        }
        layout(scrollView, distance: distance)
    }

    /// VoiceOver's three-finger scroll down at the top of the list, as `UIRefreshControl` answers it.
    public func accessibilityRefresh() -> Bool {
        guard let scrollView, !isRefreshing, !scrollView.isDragging, distance(scrollView) >= -1 else { return false }
        begin(pulled: false)
        return true
    }

    /// The finger took the list (it stops a slide where it is) or let go of it (from the scroll
    /// view's pan, after UIScrollView's own handling of it).
    fileprivate func panned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began: stopMotion()
        case .ended, .cancelled, .failed:
            lifted(velocity: scrollView.map { -pan.velocity(in: $0).y } ?? 0)
        default: break
        }
    }

    /// The finger let go. `velocity`: the list's, in points per second (positive: the rows moving up).
    func lifted(velocity: CGFloat = 0) {
        guard let scrollView else { return }
        trace("L\(Int(velocity))", scrollView)
        if isRefreshing {
            if liftedAt == nil {
                liftedAt = now
                startDeadline()
            }
            openSlot(scrollView, velocity: velocity)
            waitToEnd()
        } else if held != 0 {
            closeSlot(scrollView)
        }
    }

    /// `pulled`: a finger's pull armed it (the arm haptic plays), not VoiceOver.
    private func begin(pulled: Bool) {
        guard let scrollView else { return }
        isRefreshing = true
        onRefreshingChanged?(true)
        workDone = false
        liftedAt = nil
        turn &+= 1
        let thisTurn = turn
        awaitsRelease = scrollView.isDragging
        if pulled { playArmHaptic(scrollView) }
        armHaptic = nil
        indicator.startSpinning()
        layout(scrollView, distance: distance(scrollView))
        #if DEBUG
        turnStarted = now
        tracedMoves = 0
        tracedTops = 0
        startWatching()
        #endif
        trace("B", scrollView)
        if !scrollView.isDragging {
            // VoiceOver: no finger holds the list, so the rows move down to show the wheel now.
            liftedAt = now
            startDeadline()
            openSlot(scrollView, velocity: 0)
        }
        let pacer = pacer
        Task { @MainActor [weak self] in
            // At least `RefreshPacer.minimumVisible` from here, however soon the reload answers.
            await pacer.run { await self?.action() }
            // A read that outlived its refresh (the deadline ended it) ends nothing newer.
            guard let self, self.turn == thisTurn, self.isRefreshing else { return }
            self.workDone = true
            self.waitToEnd()
        }
    }

    /// The bound on the wheel: ``longestHoldAfterLift`` after the lift the refresh ends, whether or not
    /// its read answered, the rows are in the slot, or a finger holds the list again.
    private func startDeadline() {
        deadline?.cancel()
        let thisTurn = turn
        let longest = longest
        deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: longest)
            guard !Task.isCancelled, let self, self.turn == thisTurn, self.isRefreshing else { return }
            self.deadline = nil
            if let scrollView = self.scrollView { self.trace("D", scrollView) }
            self.end()
        }
    }

    /// Ends the refresh once its work is done and the rows have rested in the slot for
    /// ``holdAfterLift`` since the finger lifted. Under a finger that never lifted it ends now,
    /// as UIKit's: the wheel shrinks away and the list springs to its top when the finger lifts.
    private func waitToEnd() {
        guard isRefreshing, workDone, let scrollView else { return }
        endWait?.cancel()
        endWait = nil
        guard let liftedAt else { return end() }
        // Lifted, then held again: it ends after the next lift.
        if scrollView.isDragging { return }
        let rest = hold - .seconds(now - liftedAt)
        if rest > .zero {
            endWait = Task { @MainActor [weak self] in
                try? await Task.sleep(for: rest)
                guard !Task.isCancelled else { return }
                self?.endWait = nil
                self?.waitToEnd()
            }
            return
        }
        // Still springing into the slot: the spring ends it once the rows are within a point of the
        // slot (Mail's rows are too, 0.6 s after the lift; the close carries on from where they are).
        if case .settle = motion?.kind, abs(held - Self.slotHeight) >= 1 { return }
        end()
    }

    private func end() {
        guard isRefreshing else { return }
        isRefreshing = false
        onRefreshingChanged?(false)
        workDone = false
        liftedAt = nil
        endWait?.cancel()
        endWait = nil
        deadline?.cancel()
        deadline = nil
        #if DEBUG
        RefreshLedger.turned(seconds: now - turnStarted)
        #endif
        if let scrollView { trace("E", scrollView) }
        indicator.stopSpinning { [weak self] in
            guard let self, let scrollView = self.scrollView else { return }
            self.layout(scrollView, distance: self.distance(scrollView))
            #if DEBUG
            if !self.isRefreshing { self.stopWatching() }
            #endif
        }
        // Under a finger the slot closes when it lifts (`lifted`).
        guard let scrollView, !scrollView.isDragging else { return }
        closeSlot(scrollView)
    }

    // MARK: The slot

    /// The rows go to rest `slotHeight` under the field. The gap the finger left becomes the list's
    /// top inset, so the list is at its top with the rows where they were (UIScrollView's bounce,
    /// which aims at the top it read before the slot, stops there), and the inset then springs to the
    /// slot's height, from the list's velocity at the lift. Resting at its top (VoiceOver), the rows
    /// move down to show the wheel. Scrolled into the rows, the slot is above them, out of sight, and
    /// the list's own scroll goes on.
    private func openSlot(_ scrollView: UIScrollView, velocity: CGFloat) {
        stopMotion()
        let gap = distance(scrollView)
        guard gap > -1 else {
            if held != Self.slotHeight { setHeld(Self.slotHeight, in: scrollView, pinToTop: false) }
            return
        }
        let from = max(gap, 0)
        setHeld(from, in: scrollView, pinToTop: true)
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        trace("O\(Int(gap))", scrollView)
        guard abs(from - Self.slotHeight) > 0.5 || abs(velocity) > 1 else {
            return setHeld(Self.slotHeight, in: scrollView, pinToTop: true)
        }
        run(Motion(kind: .settle(velocity: velocity), start: now, top: scrollView.adjustedContentInset.top - held,
                   fromHeld: from, toHeld: Self.slotHeight, written: scrollView.contentOffset.y,
                   lift: slideLift(scrollView)))
    }

    /// The slot closes: the rows and the wheel above them ride back up together to the list's top.
    /// The list stays at its top every frame, so the search drawer never reads it as a scroll into
    /// the rows and collapses. Scrolled into the rows, the slot is out of sight and just goes.
    private func closeSlot(_ scrollView: UIScrollView) {
        stopMotion()
        guard held != 0 else { return }
        let top = scrollView.adjustedContentInset.top - held
        let resting = scrollView.contentOffset.y <= -top + 1
        guard resting, scrollView.window != nil else { return setHeld(0, in: scrollView, pinToTop: resting) }
        // From where the rows are: in the slot, a little into it, or pulled past it.
        let from = max(distance(scrollView), 0)
        setHeld(from, in: scrollView, pinToTop: true)
        trace("C\(Int(from))", scrollView)
        run(Motion(kind: .close, start: now, top: top, fromHeld: from, toHeld: 0, written: scrollView.contentOffset.y,
                   lift: slideLift(scrollView)))
    }

    /// How far above its top a slide holds the list while it moves: a pixel, so an open search drawer
    /// never reads the list as scrolled into its rows and gives a point (``motionFrame()``); none while
    /// the drawer is tucked away under the bar. A tucked drawer read that pixel as a pull and opened a
    /// point; the next frame followed the higher top and lifted the list a pixel above it again, so a
    /// slide drew the drawer part-way open, about a point a frame, and left it there: an empty bar,
    /// without the placeholder and the magnifier UIKit hides in a part-open drawer, until a finger
    /// pulled it open (a VoiceOver refresh with the drawer tucked, as it is from launch; 2026-12-06).
    /// A tucked drawer has nothing to give, so the list's own top is safe.
    private func slideLift(_ scrollView: UIScrollView) -> CGFloat {
        if let search = PullDownSearch.searchBar(over: scrollView), search.frame.height < 1 { return 0 }
        return 1 / max(scrollView.traitCollection.displayScale, 1)
    }

    private func setHeld(_ value: CGFloat, in scrollView: UIScrollView, pinToTop: Bool) {
        let change = value - held
        held = value
        if change != 0 { scrollView.contentInset.top += change }
        if pinToTop { scrollView.contentOffset.y = -scrollView.adjustedContentInset.top }
    }

    /// A slide of the list's top inset, drawn frame by frame with the list pinned to its top: the
    /// settle into the slot (the rows' bounce, which Reduce Motion keeps as it keeps UIScrollView's)
    /// or the slot closing.
    struct Motion {
        enum Kind: Equatable {
            /// Into the slot, from the finger's lift, at the list's velocity then (points per second;
            /// positive: the rows moving up).
            case settle(velocity: CGFloat)
            case close
        }

        var kind: Kind
        var start: CFTimeInterval
        /// The list's top inset without this control's: the list rests at `-(top + held)`. It only
        /// grows during a slide (the search drawer opening further), never shrinks.
        var top: CGFloat
        var fromHeld: CGFloat
        var toHeld: CGFloat
        /// Where this slide last put the list: anything else that moves it stops the slide.
        var written: CGFloat
        /// How far above its top the list is held while it moves (``slideLift(_:)``).
        var lift: CGFloat
        /// Frames drawn so far (the DEBUG trace notes the first few).
        var frames = 0

        /// How far along at `elapsed` seconds (0 to 1; the settle is critically damped, so it never
        /// passes the slot), and whether it is done.
        func progress(_ elapsed: CFTimeInterval) -> (CGFloat, done: Bool) {
            switch kind {
            case let .settle(velocity):
                let x0 = Double(fromHeld - toHeld)
                guard abs(x0) > 0.01 else { return (1, true) }
                // x(t) = (x0 + (v0 + w x0) t) e^(-w t), x the inset past the slot. The rows moving up
                // at the lift shrink the inset: v0 = -velocity.
                let omega = ListPullToRefresh.settleOmega
                let v0 = Double(-velocity)
                let x = (x0 + (v0 + omega * x0) * elapsed) * exp(-omega * elapsed)
                let done = elapsed > 1 || (abs(x) < 0.25 && elapsed > 0.05)
                return (done ? 1 : CGFloat(1 - x / x0), done)
            case .close:
                let t = min(max(elapsed / ListPullToRefresh.closeDuration, 0), 1)
                // Ease in and out (smoothstep), as Mail's: slow to leave, slow to land.
                return (CGFloat(t * t * (3 - 2 * t)), t >= 1)
            }
        }
    }

    /// Tests: the clock slides and the hold read, with a slide's frames drawn by `stepMotion()`
    /// instead of the display link.
    var steppedClock: (() -> CFTimeInterval)?
    /// The list is sliding (tests).
    var isSliding: Bool { motion != nil }
    var slideKind: Motion.Kind? { motion?.kind }
    /// Draws the slide's next frame at `steppedClock`'s time (tests).
    func stepMotion() { motionFrame() }
    private var now: CFTimeInterval { steppedClock?() ?? CACurrentMediaTime() }

    private func run(_ motion: Motion) {
        self.motion = motion
        guard steppedClock == nil, link == nil else { return }
        let link = CADisplayLink(target: LinkTarget(self) { $0.motionFrame() }, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    fileprivate func motionFrame() {
        guard var motion, let scrollView else { return stopMotion() }
        // A finger took the list, or something else moved it (a reveal, a scroll to an item):
        // stop following the slide; the slot keeps what it has, and the next lift settles it.
        guard !scrollView.isTracking else {
            trace("Xtrack", scrollView)
            return stopMotion()
        }
        // Moved and now in its rows: something else scrolled it. A move that leaves it at its top is
        // UIKit keeping the rows still while the search drawer's height changed under the bar.
        let liveTop = scrollView.adjustedContentInset.top
        if abs(scrollView.contentOffset.y - motion.written) >= 0.5, scrollView.contentOffset.y > -liveTop + 0.5 {
            trace("Xmoved\(Int(motion.written))", scrollView)
            stopMotion()
            // The rest of it goes with the list left where it is (an inset moves no row).
            setHeld(motion.toHeld, in: scrollView, pinToTop: false)
            if case .settle = motion.kind { waitToEnd() }
            return
        }
        // The top under the bar, never lower than at the slide's start: a drawer that gave a point
        // under the slide is pulled back open, not followed down.
        motion.top = max(motion.top, liveTop - held)
        let (progress, done) = motion.progress(now - motion.start)
        // On whole pixels, and a pixel above the list's top while it moves, never into its rows: a list
        // a fraction of a point into its rows starts the search drawer collapsing, and under Home's
        // SwiftUI list the bar's own offset correction then carried that on, a point a step, until the
        // drawer was shut (the 2026-12-05 runs, `T` steps in the ledger's trace). At rest, at its top.
        // Over a tucked drawer, at its top all along (`lift` 0): the pixel would open it.
        let scale = max(scrollView.traitCollection.displayScale, 1)
        let value = motion.fromHeld + (motion.toHeld - motion.fromHeld) * progress
        setHeld(done ? motion.toHeld : (value * scale).rounded() / scale, in: scrollView, pinToTop: false)
        scrollView.contentOffset.y = -(motion.top + held) - (done ? 0 : motion.lift)
        motion.written = scrollView.contentOffset.y
        motion.frames += 1
        self.motion = motion
        if motion.frames <= 3 { trace("F", scrollView) }
        layout(scrollView, distance: distance(scrollView))
        // A refresh whose hold is up and whose work is done waits only for the rows to be within a
        // point of the slot.
        if !done, case .settle = motion.kind, isRefreshing, workDone, endWait == nil,
           abs(held - motion.toHeld) < 1 {
            return waitToEnd()
        }
        guard done else { return }
        trace("S\(motion.frames)", scrollView)
        stopMotion()
        // The rows came to rest in the slot: a refresh whose time is up ends now.
        if case .settle = motion.kind { waitToEnd() }
    }

    private func stopMotion() {
        link?.invalidate()
        link = nil
        motion = nil
    }

    // MARK: The wheel

    /// Pulling, the wheel sits in the gap above the rows: centred in it while the gap is smaller
    /// than the slot, then right under the search field. Turning (and shrinking away), it is in
    /// the slot's middle, or right under the field while the list is pulled further: never less
    /// than half the slot above the first row, and it moves with the rows when the slot closes.
    private func layout(_ scrollView: UIScrollView, distance: CGFloat) {
        let gap = max(distance, 0)
        let turning = isRefreshing || indicator.isCollapsing
        let visible = turning || (gap > 0 && indicator.shownTicks > 0)
        indicator.isHidden = !visible
        guard visible else { return }
        let size = ListRefreshIndicator.side
        let slot = Self.slotHeight
        // Content coordinates: the rows start at y = 0 and the search field's bottom is at -distance.
        let centerY = turning ? min(-gap + slot / 2, -slot / 2) : -gap + min(gap, slot) / 2
        indicator.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        indicator.center = CGPoint(x: scrollView.bounds.midX, y: centerY)
    }

    // MARK: DEBUG readout

    /// UI tests (`CMUX_MOBILE_REFRESH_LEDGER=1`): one step in the ledger's trace, with the list's
    /// offset, top inset (adjusted and its own), the slot, a finger and a coast, `t` ms into the turn.
    private func trace(_ step: @autoclosure () -> String, _ scrollView: UIScrollView) {
        #if DEBUG
        guard RefreshLedger.isWatching else { return }
        let s = scrollView
        RefreshLedger.trace("\(step()),t\(Int((now - turnStarted) * 1_000)),o\(Int(s.contentOffset.y)),a\(Int(s.adjustedContentInset.top))"
            + ",i\(Int(s.contentInset.top)),h\(Int(held)),d\(s.isDragging ? 1 : 0)\(s.isDecelerating ? 1 : 0)")
        #endif
    }

    #if DEBUG
    /// The trace's view of the list moving: the top without the slot changing (the search drawer, a
    /// SwiftUI inset), and the first moves no slide or finger made while the slot is open.
    private func traceScroll(_ scrollView: UIScrollView) {
        guard RefreshLedger.isWatching else { return }
        let top = scrollView.adjustedContentInset.top - held
        if abs(top - tracedTop) > 0.5 {
            // The first dozen in a turn: a drawer that runs away steps a point at a time.
            if tracedTops < 12 { trace("T\(Int(tracedTop))", scrollView) }
            tracedTops += 1
            tracedTop = top
        }
        if held != 0, motion == nil, !scrollView.isTracking, tracedMoves < 6 {
            tracedMoves += 1
            trace("M", scrollView)
        }
    }

    /// UI tests (`CMUX_MOBILE_REFRESH_LEDGER=1`): each frame while the wheel turns or shrinks away,
    /// how far the first row or header on screen is under the wheel, as drawn (presentation layers).
    /// A negative gap is the wheel over a row: the 2026-12-03 control's overlap.
    private func startWatching() {
        guard RefreshLedger.isWatching, watch == nil else { return }
        let link = CADisplayLink(target: LinkTarget(self) { $0.watchFrame() }, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        watch = link
    }

    private func stopWatching() {
        watch?.invalidate()
        watch = nil
    }

    fileprivate func watchFrame() {
        guard let scrollView, isRefreshing || indicator.isCollapsing else { return stopWatching() }
        guard !indicator.isHidden else { return }
        let wheel = indicator.layer.presentation() ?? indicator.layer
        guard wheel.opacity > 0.05 else { return }
        RefreshLedger.wheelFrame(clearance: Double(Self.clearance(below: wheel.frame, in: scrollView)))
    }

    /// The gap from `wheel` (in the list's content coordinates) down to the first row or header on
    /// screen, as drawn; `.greatestFiniteMagnitude` with none. Rows and headers start at the content's
    /// top or below it; a view that starts above it is a section's background, which a list layout
    /// stretches up over the pull (Workspaces' reached 1,700 pt above its first row).
    static func clearance(below wheel: CGRect, in scrollView: UIScrollView) -> CGFloat {
        var top = CGFloat.greatestFiniteMagnitude
        for view in scrollView.subviews where view is UICollectionReusableView && !view.isHidden && view.alpha > 0.01 {
            let frame = (view.layer.presentation() ?? view.layer).frame
            guard frame.height > 1, frame.minY > -0.5, frame.maxY > wheel.minY else { continue }
            top = min(top, frame.minY)
        }
        return top == .greatestFiniteMagnitude ? top : top - wheel.maxY
    }
    #endif
}

/// The scroll view's pan, for the control (which is not an `NSObject`).
@MainActor
private final class PanTarget: NSObject {
    weak var owner: ListPullToRefresh?

    @objc func panned(_ pan: UIPanGestureRecognizer) {
        owner?.panned(pan)
    }
}

/// A display link's target that does not keep the control alive.
@MainActor
private final class LinkTarget: NSObject {
    weak var owner: ListPullToRefresh?
    let frame: @MainActor (ListPullToRefresh) -> Void

    init(_ owner: ListPullToRefresh, _ frame: @escaping @MainActor (ListPullToRefresh) -> Void) {
        self.owner = owner
        self.frame = frame
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else { return link.invalidate() }
        frame(owner)
    }
}

/// The refresh wheel: 8 rounded ticks around a centre, as `UIRefreshControl`
/// draws them (30 pt across, measured on the iOS 27 simulator), and nothing else:
/// no glass, fill or shadow behind them, pulled or turning.
@MainActor
final class ListRefreshIndicator: UIView {
    /// The wheel's frame (its ticks reach 15 pt from the centre).
    static let side: CGFloat = 40
    private static let count = 8
    private var ticks: [CAShapeLayer] = []
    private let wheel = CALayer()
    private(set) var shownTicks = 0
    private(set) var isCollapsing = false
    private var collapse: UIViewPropertyAnimator?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityIdentifier = "list.refresh"
        layer.addSublayer(wheel)
        for index in 0 ..< Self.count {
            let tick = CAShapeLayer()
            tick.lineCap = .round
            tick.lineWidth = 3.7
            tick.opacity = 0
            // Clockwise from the top.
            let angle = CGFloat(index) / CGFloat(Self.count) * 2 * .pi - .pi / 2
            let path = UIBezierPath()
            let inner: CGFloat = 6, outer: CGFloat = 13.3
            path.move(to: CGPoint(x: cos(angle) * inner, y: sin(angle) * inner))
            path.addLine(to: CGPoint(x: cos(angle) * outer, y: sin(angle) * outer))
            tick.path = path.cgPath
            wheel.addSublayer(tick)
            ticks.append(tick)
        }
        applyColor()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ListRefreshIndicator, _) in self.applyColor() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wheel.frame = bounds
        for tick in ticks { tick.position = CGPoint(x: bounds.midX, y: bounds.midY) }
        CATransaction.commit()
    }

    private func applyColor() {
        let color = UIColor.secondaryLabel.resolvedColor(with: traitCollection).cgColor
        for tick in ticks { tick.strokeColor = color }
    }

    /// While pulling: the first `count` ticks, clockwise from the top.
    func showTicks(_ count: Int) {
        guard count != shownTicks, !isCollapsing else { return }
        shownTicks = count
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, tick) in ticks.enumerated() { tick.opacity = index < count ? 0.55 : 0 }
        CATransaction.commit()
    }

    /// Refreshing: the wheel turns one tick at a time, its head darkest.
    func startSpinning() {
        collapse?.stopAnimation(true)
        collapse = nil
        isCollapsing = false
        transform = .identity
        alpha = 1
        shownTicks = Self.count
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, tick) in ticks.enumerated() {
            // The head is the last tick clockwise; the ones behind it fade.
            let behind = (Self.count - 1 - index)
            tick.opacity = Float(max(1 - Double(behind) * 0.12, 0.16))
        }
        CATransaction.commit()
        // An activity indicator turns under Reduce Motion too (it shows work, not motion);
        // it steps a tick at a time, as UIActivityIndicatorView does.
        let turn = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        turn.values = (0 ... Self.count).map { CGFloat($0) / CGFloat(Self.count) * 2 * .pi }
        turn.calculationMode = .discrete
        turn.duration = 1
        turn.repeatCount = .infinity
        turn.isRemovedOnCompletion = false
        wheel.add(turn, forKey: "turn") // motion: allow activity indicator (shows work; discrete steps, as UIActivityIndicatorView)
    }

    /// Done: the wheel shrinks away (fades under Reduce Motion), as `UIRefreshControl`'s
    /// wheel does; `done` runs once it is gone.
    func stopSpinning(_ done: (() -> Void)? = nil) {
        isCollapsing = true
        let theme = CmuxMobileTheme.standard
        let animator = theme.motion.snap.animator()
        let reduce = UIAccessibility.isReduceMotionEnabled
        animator.addAnimations { [weak self] in
            guard let self else { return }
            self.alpha = 0
            if !reduce { self.transform = CGAffineTransform(scaleX: 0.01, y: 0.01) }
        }
        animator.addCompletion { [weak self] position in
            guard let self, position == .end else { return }
            self.reset()
            done?()
        }
        collapse = animator
        animator.startAnimation()
    }

    private func reset() {
        wheel.removeAnimation(forKey: "turn")
        collapse = nil
        isCollapsing = false
        transform = .identity
        alpha = 1
        shownTicks = -1
        showTicks(0)
        isHidden = true
    }
}
#endif

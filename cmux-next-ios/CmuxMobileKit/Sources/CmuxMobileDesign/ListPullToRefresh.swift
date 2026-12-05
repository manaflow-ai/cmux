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
/// the list. This control stays in the list: the bar never moves. Its pull uses
/// the numbers UIKit's control uses when it does stay in a list (a search drawer
/// that is always shown): 8 ticks that fill in clockwise as the list is pulled,
/// and a refresh at 186 pt of pull.
///
/// The refresh never moves the rows: it opens no slot above them. Once it starts,
/// the wheel turns `overlayCenter` points under the search field, over the rows,
/// as they spring back to their top (and while they are scrolled), then shrinks
/// away. A slot held open while the refresh ran moved every row down 60 pt and
/// back up again (Aziz, 2026-12-03: "there's always a weird loading spinner at the
/// top", with the rows shifting under it).
///
/// The wheel is all it draws, as the system's: nothing behind it. A glass circle
/// under the turning wheel showed for the first 0.25 s of every refresh, then
/// dropped out in one frame (Aziz's recording, 2026-12-03: "a weird glass circle
/// background somewhere behind the spinner"). One pull starts one refresh: a
/// refresh that ends while the finger still holds the list shows nothing more
/// until the finger lifts.
///
/// The pull arms with a light impact, as `UIRefreshControl`'s does, and the wheel turns
/// for at least ``RefreshPacer/minimumVisible`` even when the reload answers at once
/// (Aziz, 2026-12-04: "all swipe to refreshes should have some debouncing so that
/// there's some haptic involved. so that the user gets the feeling that something was
/// attempted"). VoiceOver's three-finger scroll refreshes with no haptic, as the
/// system's control does (its haptic belongs to the pull).
@MainActor
public final class ListPullToRefresh {
    /// Pull past the list's top that starts a refresh.
    public nonisolated static let triggerDistance: CGFloat = 186
    /// How far under the search field the turning wheel's centre stays while a refresh runs.
    public nonisolated static let overlayCenter: CGFloat = 30
    /// The gap a pulled wheel is centred in; pulled further, it rides `overlayCenter` under the
    /// field, where it turns once the refresh starts (no jump between the two).
    nonisolated static let pullRoom: CGFloat = overlayCenter * 2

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
    /// Tests: called where the arm haptic plays, instead of playing it.
    private let armed: (@MainActor () -> Void)?
    /// Readied as a pull starts, so the arm haptic plays on the frame the pull arms.
    private var armHaptic: UIImpactFeedbackGenerator?
    private let indicator = ListRefreshIndicator()
    public private(set) var isRefreshing = false
    /// This pull already started its refresh: no ticks and no second refresh until the finger
    /// lifts or the list is back at its top (a refresh that ended under a held finger started
    /// another one at once, the wheel restarting in place).
    private var awaitsRelease = false

    public convenience init(scrollView: UIScrollView, action: @escaping () async -> Void) {
        self.init(scrollView: scrollView, pacer: RefreshPacer(), armed: nil, action: action)
    }

    /// `pacer` paces each refresh; `armed`, when given, is called instead of the arm haptic (tests).
    init(scrollView: UIScrollView, pacer: RefreshPacer, armed: (@MainActor () -> Void)?,
         action: @escaping () async -> Void) {
        self.scrollView = scrollView
        self.pacer = pacer
        self.action = action
        self.armed = armed
        indicator.isHidden = true
        scrollView.insertSubview(indicator, at: 0)
    }

    /// Removes the indicator (the list lost its refresh).
    public func detach() {
        indicator.removeFromSuperview()
        armHaptic = nil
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

    /// How far the list is pulled past its top, under the bars and the search field
    /// (negative: scrolled into the rows).
    private func distance(_ scrollView: UIScrollView) -> CGFloat {
        -(scrollView.contentOffset.y + scrollView.adjustedContentInset.top)
    }

    /// Call from `scrollViewDidScroll` and `scrollViewDidChangeAdjustedContentInset`
    /// (the search drawer opening moves the gap's top).
    public func scrolled() {
        guard let scrollView else { return }
        let distance = distance(scrollView)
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

    /// `pulled`: a finger's pull armed it (the arm haptic plays), not VoiceOver.
    private func begin(pulled: Bool) {
        guard let scrollView else { return }
        isRefreshing = true
        awaitsRelease = scrollView.isDragging
        if pulled { playArmHaptic(scrollView) }
        armHaptic = nil
        indicator.startSpinning()
        layout(scrollView, distance: distance(scrollView))
        let pacer = pacer
        Task { @MainActor [weak self] in
            // At least `RefreshPacer.minimumVisible` from here, however soon the reload answers.
            await pacer.run { await self?.action() }
            self?.end()
        }
    }

    private func end() {
        guard isRefreshing else { return }
        isRefreshing = false
        // It shrinks away where it is, over the rows: nothing under it moves.
        indicator.stopSpinning { [weak self] in
            guard let self, let scrollView = self.scrollView else { return }
            self.layout(scrollView, distance: self.distance(scrollView))
        }
    }

    /// Pulling, the wheel sits in the gap above the rows: centred in it while the
    /// gap is smaller than `pullRoom`, then right under the search field. Turning
    /// (and shrinking away), it stays `overlayCenter` under the field, over the rows.
    private func layout(_ scrollView: UIScrollView, distance: CGFloat) {
        let gap = max(distance, 0)
        let overlays = isRefreshing || indicator.isCollapsing
        let visible = overlays || (gap > 0 && indicator.shownTicks > 0)
        indicator.isHidden = !visible
        guard visible else { return }
        let size = ListRefreshIndicator.side
        // Content coordinates: the rows start at y = 0 and the search field's bottom is at -distance.
        let centerY = overlays ? -distance + Self.overlayCenter : -gap + min(gap, Self.pullRoom) / 2
        // Over the rows (and their headers) while it turns; behind them while pulled, as the native wheel.
        indicator.layer.zPosition = overlays ? ListRefreshIndicator.overRows : 0
        indicator.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        indicator.center = CGPoint(x: scrollView.bounds.midX, y: centerY)
    }
}

/// The refresh wheel: 8 rounded ticks around a centre, as `UIRefreshControl`
/// draws them (30 pt across, measured on the iOS 27 simulator), and nothing else:
/// no glass, fill or shadow behind them, pulled or turning.
@MainActor
final class ListRefreshIndicator: UIView {
    /// The wheel's frame (its ticks reach 15 pt from the centre).
    static let side: CGFloat = 40
    /// Above every row and header of the list (their layers' `zPosition` is their layout `zIndex`).
    static let overRows: CGFloat = 1_000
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

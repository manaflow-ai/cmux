import CmuxDesignSystem
import UIKit

/// The push-aside team drawer: the drawer's page underneath, the tabs as a card on top.
///
/// A pan (or the bar's menu button) pushes the card aside by the drawer's width, with a spring
/// that carries the finger's speed, a rubber band past the width, a scrim, continuous corners, a
/// stroke, a shadow, and a parallax on the drawer. It is UIKit because a SwiftUI offset with a
/// drag gesture fights the lists' scrolling and the tab bar.
///
/// The rules of the pan (who gets a rightward swipe) are in `TeamDrawerController+Gestures.swift`.
final class TeamDrawerController: UIViewController {
    let model: TeamDrawerModel
    let drawerController: UIViewController
    let contentController: UIViewController

    private let shadowView = UIView()
    private let cardView = UIView()
    private let strokeView = UIView()
    private let scrimView = TeamDrawerScrim()
    private(set) var pan: UIPanGestureRecognizer!

    /// The card's translation in points (rubber-banded beyond the drawer's width).
    private var offset: CGFloat = 0
    private var trackingStart: CGFloat = 0
    private var animator: UIViewPropertyAnimator?
    private var wasPastThreshold = false
    private var isTracking = false
    /// A list row was slid open on its swipe actions when the current touch began.
    var listRowOpenAtTouchDown = false
    /// Reduce Motion: the drawer settles in place instead of sliding (a drag still follows the
    /// finger).
    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    /// How far open the card must be, on release without speed, to stay open; crossing it during a
    /// pan gives one tick.
    private static let openThreshold: CGFloat = 0.4
    /// A release faster than this (points per second) decides by its direction alone.
    private static let flickSpeed: CGFloat = 300

    init(model: TeamDrawerModel, drawer: UIViewController, content: UIViewController) {
        self.model = model
        drawerController = drawer
        contentController = content
        super.init(nibName: nil, bundle: nil)
        model.controller = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var drawerWidth: CGFloat { Sizing.sidebarWidth(forScreenWidth: view.bounds.width) }
    private var progress: CGFloat { drawerWidth > 0 ? min(max(offset / drawerWidth, 0), 1) : 0 }

    override func viewDidLoad() {
        super.viewDidLoad()
        let ground = Palette.bg.uiColor
        view.backgroundColor = ground

        addChild(drawerController)
        drawerController.view.backgroundColor = ground
        view.addSubview(drawerController.view)
        drawerController.didMove(toParent: self)

        shadowView.backgroundColor = ground
        shadowView.layer.shadowColor = UIColor.black.cgColor
        shadowView.layer.shadowOpacity = Sizing.cardShadowOpacity
        shadowView.layer.shadowRadius = Sizing.cardShadowRadius
        shadowView.layer.shadowOffset = Sizing.cardShadowOffset
        shadowView.layer.cornerRadius = Radius.sidebarCard
        shadowView.layer.cornerCurve = .continuous
        shadowView.isUserInteractionEnabled = false
        view.addSubview(shadowView)

        cardView.clipsToBounds = true
        cardView.layer.cornerCurve = .continuous
        cardView.backgroundColor = ground
        view.addSubview(cardView)
        addChild(contentController)
        cardView.addSubview(contentController.view)
        contentController.didMove(toParent: self)

        scrimView.backgroundColor = Palette.scrim.uiColor
        scrimView.isAccessibilityElement = true
        scrimView.accessibilityLabel = String(localized: "Close teams")
        scrimView.accessibilityTraits = .button
        scrimView.onActivate = { [weak self] in self?.setOpen(false, velocity: 0) }
        scrimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(scrimTapped)))
        cardView.addSubview(scrimView)

        strokeView.isUserInteractionEnabled = false
        strokeView.backgroundColor = .clear
        strokeView.layer.borderWidth = Sizing.hairline
        strokeView.layer.cornerRadius = Radius.sidebarCard
        strokeView.layer.cornerCurve = .continuous
        view.addSubview(strokeView)

        pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(EdgeSwipePriority())
        // UIKit starts closing an open list row as the finger lands, before the pan asks to
        // begin: whether a row was open is read at touch-down.
        view.addGestureRecognizer(TouchDownProbe { [weak self] in self?.noteTouchDown() })

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (self: Self, _) in
            self.colorStroke()
        }
        colorStroke()
        apply()
        // Closed at launch: the drawer is out of the accessibility tree and off screen until it
        // opens.
        publish(open: model.isOpen)
        setDrawerPresent(model.isOpen)
    }

    private func colorStroke() {
        strokeView.layer.borderColor = Palette.cardStroke.uiColor.resolvedColor(with: traitCollection).cgColor
    }

    /// The closed drawer is hidden, so VoiceOver and the accessibility tree never reach controls
    /// that cannot be seen; it is shown again as soon as a drag or an open begins.
    private func setDrawerPresent(_ present: Bool) {
        if present { sizeDrawer() }
        if drawerController.view.isHidden == present { drawerController.view.isHidden = !present }
    }

    /// The drawer's frame for the container's current bounds; a no-op when it already has it.
    private func sizeDrawer() {
        let frame = CGRect(x: 0, y: 0, width: drawerWidth, height: view.bounds.height)
        let transform = drawerController.view.transform
        drawerController.view.transform = .identity
        if drawerController.view.frame != frame { drawerController.view.frame = frame }
        drawerController.view.transform = transform
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        for card in [shadowView, cardView, strokeView] where card.bounds.size != bounds.size {
            let transform = card.transform
            card.transform = .identity
            card.frame = bounds
            card.transform = transform
        }
        contentController.view.frame = cardView.bounds
        scrimView.frame = cardView.bounds
        shadowView.layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: Radius.sidebarCard).cgPath
        // The closed drawer is hidden: it takes the new size when it shows (`setDrawerPresent`).
        // Resized here it would lay out its whole list on every rotation, for a view nobody sees.
        if !drawerController.view.isHidden { sizeDrawer() }
        if animator == nil, !isTracking {
            offset = model.isOpen ? drawerWidth : 0
            apply()
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        guard model.isOpen else { return false }
        setOpen(false, velocity: 0)
        return true
    }

    // MARK: - Geometry

    /// Writes every derived property from `offset`. Called per frame while tracking and inside
    /// animation blocks while settling.
    private func apply() {
        let progress = progress
        let card = CGAffineTransform(translationX: offset, y: 0)
        cardView.transform = card
        shadowView.transform = card
        strokeView.transform = card
        drawerController.view.transform = CGAffineTransform(translationX: -Sizing.sidebarParallax * (1 - progress), y: 0)
        scrimView.alpha = progress
        strokeView.alpha = progress
        shadowView.alpha = progress
    }

    private func setCorners(rounded: Bool) {
        cardView.layer.cornerRadius = rounded ? Radius.sidebarCard : 0
    }

    private func publish(open: Bool) {
        model.isOpen = open
        scrimView.isUserInteractionEnabled = open
        contentController.view.accessibilityElementsHidden = open
        drawerController.view.accessibilityElementsHidden = !open
        scrimView.isAccessibilityElement = open
    }

    // MARK: - Opening and closing

    func setOpen(_ open: Bool, velocity: CGFloat) {
        settle(open: open, velocity: velocity)
    }

    private func settle(open: Bool, velocity: CGFloat) {
        let target: CGFloat = open ? drawerWidth : 0
        let distance = target - offset
        // UISpringTimingParameters takes velocity relative to the remaining distance.
        let relativeVelocity = abs(distance) > 0.5 ? velocity / distance : 0
        animator?.stopAnimation(true)
        animator = nil
        setCorners(rounded: true)
        setDrawerPresent(true)
        publish(open: open)
        offset = target
        if reducesMotion() {
            apply()
            didSettle(open: open)
            return
        }
        let animator = Motion.drawer.animator(initialVelocity: relativeVelocity)
        animator.addAnimations { [weak self] in self?.apply() }
        animator.addCompletion { [weak self] position in
            guard let self, position == .end else { return }
            self.animator = nil
            self.didSettle(open: open)
        }
        animator.isInterruptible = true
        self.animator = animator
        animator.startAnimation()
    }

    /// The drawer at rest: a closed card loses its corners and the drawer leaves the screen and
    /// the accessibility tree; an open one takes VoiceOver's focus.
    private func didSettle(open: Bool) {
        if !open {
            setCorners(rounded: false)
            setDrawerPresent(false)
        }
        if open { UIAccessibility.post(notification: .screenChanged, argument: drawerController.view) }
    }

    /// Captures the on-screen position (mid-animation included) as the start of a drag, so
    /// grabbing a moving card never jumps.
    private func beginTracking() {
        if let animator, animator.state == .active {
            let presented = cardView.layer.presentation()?.affineTransform().tx ?? offset
            animator.stopAnimation(true)
            self.animator = nil
            offset = presented
            apply()
        }
        setCorners(rounded: true)
        setDrawerPresent(true)
        isTracking = true
        trackingStart = offset
        wasPastThreshold = progress > Self.openThreshold
    }

    private func track(translationX: CGFloat) {
        let width = drawerWidth
        let raw = trackingStart + translationX
        offset = raw > width ? width + (raw - width) / 3 : max(0, raw)
        apply()
        let past = progress > Self.openThreshold
        if past != wasPastThreshold {
            wasPastThreshold = past
            Haptics.threshold()
        }
    }

    private func endTracking(velocityX: CGFloat) {
        isTracking = false
        let open: Bool
        if velocityX > Self.flickSpeed {
            open = true
        } else if velocityX < -Self.flickSpeed {
            open = false
        } else {
            open = progress > Self.openThreshold
        }
        settle(open: open, velocity: velocityX)
    }

    func crossfadeContent() {
        guard let snapshot = contentController.view.snapshotView(afterScreenUpdates: false) else { return }
        snapshot.frame = contentController.view.frame
        cardView.insertSubview(snapshot, belowSubview: scrimView)
        let fade = UIViewPropertyAnimator(duration: Motion.gentle.duration, dampingRatio: 1) { snapshot.alpha = 0 }
        fade.addCompletion { _ in snapshot.removeFromSuperview() }
        fade.startAnimation()
    }

    @objc private func scrimTapped() {
        setOpen(false, velocity: 0)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            cancelCompetingScrolls()
            beginTracking()
        case .changed:
            track(translationX: recognizer.translation(in: view).x)
        case .ended, .cancelled, .failed:
            endTracking(velocityX: recognizer.state == .ended ? recognizer.velocity(in: view).x : 0)
        default:
            break
        }
    }
}

#if os(iOS)
import CmuxMobileDesign
import CmuxMobileSupport
import QuartzCore
import SwiftUI
import UIKit

/// Engine B's screen: the hand-rolled list (`BListView`) with the composer docked to the keyboard, the
/// empty state and the jump button. The keyboard, inset and fold-hold rules are the current engine's
/// (`ChatTranscriptController`), so the composer and the transcript move in lockstep the same way; what
/// differs is the list under them, and how the list follows new content: a streamed line slides in over
/// 0.15 s (ease-in-out) and a new row over 0.40 s on Telegram's curve (TARGETS.md).
@MainActor
final class BTranscriptController: UIViewController, UIScrollViewDelegate, ChatTranscriptScrolling, ChatBenchProbe {
    let placement: ChatDockPlacement
    let surface: AgentChatSurface
    var topInset: CGFloat? { didSet { if oldValue != topInset { view.setNeedsLayout() } } }
    var onUserScroll: ((CGFloat) -> Void)?

    let list: BTranscriptList
    private var listView: BListView { list.view }
    private let topShelf = UIView()
    private let topFade = BTopFade()
    let emptyHost: UIHostingController<AnyView>
    private var dockHost: UIHostingController<AnyView>?
    private var dockContainer: PassthroughView?
    private let jumpHost: UIHostingController<AnyView>
    private let dockGuide = UILayoutGuide()
    let openArea = UILayoutGuide()
    private var openAreaTop: NSLayoutConstraint?
    private var dockHeightConstraint: NSLayoutConstraint?
    private var externalRestBottom: NSLayoutConstraint?
    private var externalRestBottomMax: NSLayoutConstraint?
    private var contentHeight: CGFloat = 0
    private var stackHeight: CGFloat = 96
    private var insetStackHeight: CGFloat?
    private var positionedInitially = false
    private var shownIdentity: ObjectIdentifier?
    private var keyboardPin: NSLayoutConstraint?
    private var fallbackPin: NSLayoutConstraint?
    private let notifiedKeyboard = UILayoutGuide()
    private var notifiedKeyboardTop: NSLayoutConstraint?
    private var dragLink: CADisplayLink?
    private static var layoutGuideStalls = false
    private var lastOffsetY: CGFloat = 0
    private var jumpVisibility: JumpToBottomVisibility
    private var externalRest: CGFloat?
    private var foldHolding = false
    private var zoomHold = TranscriptZoomHold()
    private var zoomLink: CADisplayLink?
    private var foldHoldCap: Task<Void, Never>?
    /// The follow animation running (a streamed line or a new row sliding in).
    private var follow: UIViewPropertyAnimator?
    private var followHold: Int?
    private var jumpHold: Int?
    #if DEBUG
    private var frameLog: BFrameLog?
    #endif

    init(context: ChatEngineContext) {
        placement = context.placement
        surface = context.surface
        list = BTranscriptList(store: context.store, surface: context.surface)
        emptyHost = UIHostingController(rootView: context.empty)
        if context.dock != nil { dockHost = UIHostingController(rootView: AnyView(EmptyView())) }
        jumpHost = UIHostingController(rootView: context.jump)
        jumpVisibility = JumpToBottomVisibility(isShown: context.surface.showJump)
        shownIdentity = ObjectIdentifier(context.store)
        super.init(nibName: nil, bundle: nil)
        listView.didLayout = { [weak self] in self?.transcriptLaidOut() }
        list.context.foldHold = TranscriptFoldHold(
            begin: { [weak self] in self?.holdForDisclosure() },
            end: { [weak self] in self?.endFoldHold() },
            swap: { [weak self] in self?.list.showSettlingRows() },
            resize: { [weak self] in self?.list.resizeForFold() }
        )
        if let dock = context.dock { dockHost?.rootView = Self.measuring(dock) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func measuring(_ view: AnyView) -> AnyView {
        AnyView(
            ProposedWidthLayout { view }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        )
    }

    var rowContext: ChatRowContext { list.context }

    func update(store: AgentChatStore, empty: AnyView, dock: AnyView?, jump: AnyView) {
        let identity = ObjectIdentifier(store)
        if let shown = shownIdentity, shown != identity {
            endFoldHold(force: true)
            list.show(store: store)
            list.context.foldHold = TranscriptFoldHold(
                begin: { [weak self] in self?.holdForDisclosure() },
                end: { [weak self] in self?.endFoldHold() },
                swap: { [weak self] in self?.list.showSettlingRows() },
                resize: { [weak self] in self?.list.resizeForFold() }
            )
            emptyHost.rootView = empty
            if let dock { dockHost?.rootView = Self.measuring(dock) }
            jumpHost.rootView = jump
            positionedInitially = false
            surface.following = true
        }
        shownIdentity = identity
        jumpHost.view.isUserInteractionEnabled = surface.showJump
        if placement == .external { externalMetricsChanged() }
    }

    func applyChatLook(_ look: CmuxMobileChatLook?) {
        loadViewIfNeeded()
        let background: UIColor = look == nil ? .cmuxMobileBackground : .clear
        if listView.backgroundColor != background { listView.backgroundColor = background }
        let style = look?.interfaceStyle ?? .unspecified
        if overrideUserInterfaceStyle != style { overrideUserInterfaceStyle = style }
        topFade.ground = look?.groundColor
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.keyboardLayoutGuide.followsUndockedKeyboard = false
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        view.addLayoutGuide(dockGuide)
        view.addLayoutGuide(openArea)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: BTranscriptController, _: UITraitCollection) in
            if let display = controller.appliedDisplay { controller.applyDisplay(display) }
        }
        listView.translatesAutoresizingMaskIntoConstraints = false
        listView.contentInsetAdjustmentBehavior = .never
        listView.keyboardDismissMode = .interactive
        listView.alwaysBounceVertical = true
        listView.backgroundColor = .cmuxMobileBackground
        listView.topEdgeEffect.style = .soft
        list.scrollDelegate = self
        transcriptTap.addTarget(self, action: #selector(transcriptTapped(_:)))
        transcriptTap.cancelsTouchesInView = false
        transcriptTap.delegate = BTapDelegate.shared
        listView.addGestureRecognizer(transcriptTap)
        view.addSubview(listView)
        setContentScrollView(listView, for: .top)

        if placement == .external {
            topShelf.isUserInteractionEnabled = false
            view.addSubview(topShelf)
            let topEdge = UIScrollEdgeElementContainerInteraction()
            topEdge.scrollView = listView
            topEdge.edge = .top
            topShelf.addInteraction(topEdge)
            if #unavailable(iOS 27) {
                topFade.isUserInteractionEnabled = false
                topFade.isAccessibilityElement = false
                view.addSubview(topFade)
            }
        }

        for host in [emptyHost, jumpHost] + [dockHost].compactMap({ $0 }) {
            addChild(host)
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.translatesAutoresizingMaskIntoConstraints = false
        }
        emptyHost.sizingOptions = [.intrinsicContentSize]
        view.addSubview(emptyHost.view)
        emptyHost.view.isUserInteractionEnabled = false

        let openTop = openArea.topAnchor.constraint(equalTo: view.topAnchor)
        openAreaTop = openTop
        NSLayoutConstraint.activate([
            listView.topAnchor.constraint(equalTo: view.topAnchor),
            listView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            listView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            listView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dockGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dockGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            openTop,
            openArea.bottomAnchor.constraint(equalTo: dockGuide.topAnchor),
            openArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            openArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyHost.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyHost.view.centerYAnchor.constraint(equalTo: openArea.centerYAnchor),
            emptyHost.view.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -40),
        ])

        let pin = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -ChatTranscriptController.dockGap)
        pin.isActive = !Self.layoutGuideStalls
        keyboardPin = pin
        view.addLayoutGuide(notifiedKeyboard)
        let notifiedTop = notifiedKeyboard.topAnchor.constraint(equalTo: view.bottomAnchor)
        notifiedKeyboardTop = notifiedTop
        let fallback = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: notifiedKeyboard.topAnchor, constant: -ChatTranscriptController.dockGap)
        fallback.isActive = Self.layoutGuideStalls
        fallbackPin = fallback
        NSLayoutConstraint.activate([
            notifiedTop,
            notifiedKeyboard.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            notifiedKeyboard.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            notifiedKeyboard.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        switch placement {
        case .owned:
            guard let hosted = dockHost?.view else { break }
            let dock = PassthroughView()
            dock.translatesAutoresizingMaskIntoConstraints = false
            dock.addSubview(hosted)
            view.addSubview(dock)
            dockContainer = dock
            dock.interactiveHeight = 96
            let height = dockGuide.heightAnchor.constraint(equalToConstant: 96)
            dockHeightConstraint = height
            let rest = dock.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -ChatTranscriptController.dockGap)
            rest.priority = .defaultLow
            NSLayoutConstraint.activate([
                hosted.topAnchor.constraint(equalTo: dock.topAnchor),
                hosted.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
                hosted.leadingAnchor.constraint(equalTo: dock.leadingAnchor),
                hosted.trailingAnchor.constraint(equalTo: dock.trailingAnchor),
                dock.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                dock.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                dock.heightAnchor.constraint(equalToConstant: ChatTranscriptController.dockHostHeight),
                dock.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -ChatTranscriptController.dockGap),
                rest,
                height,
                dockGuide.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
            ])
            let pan = UIPanGestureRecognizer(target: self, action: #selector(dockPanned(_:)))
            pan.cancelsTouchesInView = false
            pan.delegate = BSimultaneousDelegate.shared
            dock.addGestureRecognizer(pan)
        case .external:
            let height = dockGuide.heightAnchor.constraint(equalToConstant: 96)
            dockHeightConstraint = height
            let restMax = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.topAnchor, constant: 0)
            let rest = dockGuide.bottomAnchor.constraint(equalTo: view.topAnchor, constant: 0)
            rest.priority = .defaultLow
            externalRestBottom = rest
            externalRestBottomMax = restMax
            NSLayoutConstraint.activate([height, restMax, rest])
        }

        let jump: UIView = jumpHost.view
        view.addSubview(jump)
        jump.isUserInteractionEnabled = surface.showJump
        NSLayoutConstraint.activate([
            jump.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            jump.bottomAnchor.constraint(equalTo: dockGuide.topAnchor, constant: -8),
            jump.widthAnchor.constraint(equalToConstant: ChatTranscriptController.jumpHostSize),
            jump.heightAnchor.constraint(equalToConstant: ChatTranscriptController.jumpHostSize),
        ])
        for host in [emptyHost, jumpHost] + [dockHost].compactMap({ $0 }) { host.didMove(toParent: self) }

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        surface.scroller = self
        surface.stackHeightFrame = { [weak self] in self?.stackHeightFrame($0) }
        if let height = surface.drawnStackHeight { stackHeightFrame(height) }
        if placement == .external { externalMetricsChanged() }
        #if DEBUG
        if BFrameLog.isEnabled { frameLog = BFrameLog(owner: self) }
        #endif
    }

    private var keyboardPinApplies: Bool {
        let frame = view.keyboardLayoutGuide.layoutFrame
        return frame.width >= view.bounds.width - 1 && frame.maxY >= view.bounds.maxY - 1
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        surface.scroller = self
        ChatBench.attach(self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ChatBench.detach(self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        list.boundsMayHaveChanged()
        if let pin = keyboardPin, !Self.layoutGuideStalls, pin.isActive != keyboardPinApplies {
            pin.isActive = keyboardPinApplies
            view.setNeedsLayout()
            view.layoutIfNeeded()
            return
        }
        if placement == .external, externalRest == nil { externalMetricsChanged() }
        let top = headerBottom
        if openAreaTop?.constant != top { openAreaTop?.constant = top }
        fitEmptyState()
        updateStackCeiling(headerBottom: top)
        listView.edgeTopInset = top
        if placement == .external {
            let chromeFrame = CGRect(x: 0, y: 0, width: view.bounds.width, height: top)
            if topShelf.frame != chromeFrame { topShelf.frame = chromeFrame }
            if topFade.superview != nil, topFade.frame != chromeFrame { topFade.frame = chromeFrame }
        }
        let padding = max(0, dockGuide.layoutFrame.height + ChatTranscriptController.dockGap)
        if abs(view.keyboardLayoutGuide.keyboardDismissPadding - padding) > 0.5 {
            view.keyboardLayoutGuide.keyboardDismissPadding = padding
        }
        updateInsets()
    }

    // MARK: Empty state

    var isEmpty = false {
        didSet {
            guard oldValue != isEmpty, isViewLoaded else { return }
            view.setNeedsLayout()
            if isEmpty { updateJump() }
        }
    }

    /// The empty state shows only where it fits between the header and the stack (`ChatEmptyStateFit`).
    private func fitEmptyState() {
        let content = emptyHost.view.intrinsicContentSize.height
        let fits = ChatEmptyStateFit.fits(content: content, open: openArea.layoutFrame.height)
        let alpha: CGFloat = fits ? 1 : 0
        if emptyHost.view.alpha != alpha { emptyHost.view.alpha = alpha }
        if emptyHost.view.accessibilityElementsHidden == fits { emptyHost.view.accessibilityElementsHidden = !fits }
    }

    // MARK: Insets and position

    private var headerBottom: CGFloat {
        var top = max(topInset ?? 0, view.safeAreaInsets.top)
        if let window = view.window {
            let safeTop = view.convert(CGPoint(x: 0, y: window.safeAreaInsets.top), from: window).y
            top = max(top, safeTop)
        }
        if placement == .owned, let navigation = navigationController, !navigation.isNavigationBarHidden {
            let bar = navigation.navigationBar
            top = max(top, view.convert(bar.bounds, from: bar).maxY)
        }
        return max(0, top)
    }

    private func updateStackCeiling(headerBottom: CGFloat) {
        guard view.window != nil else { return }
        var top = headerBottom + ChatTranscriptController.contentGap
        if let dock = dockContainer { top = max(top, dock.frame.minY) }
        let ceiling = view.convert(CGPoint(x: 0, y: top), to: nil).y
        if surface.stackCeiling.map({ abs($0 - ceiling) > 0.5 }) ?? true { surface.stackCeiling = ceiling }
    }

    private var bottomInset: CGFloat {
        max(0, view.bounds.maxY - (dockGuide.layoutFrame.maxY - stackHeight)) + ChatTranscriptController.contentGap
    }

    private var bottomOffset: CGPoint {
        let inset = listView.contentInset
        return CGPoint(x: 0, y: max(-inset.top, contentHeight + inset.bottom - view.bounds.height))
    }

    private var distanceFromBottom: CGFloat { bottomOffset.y - listView.contentOffset.y }

    private var scrolledDistanceFromBottom: CGFloat {
        JumpToBottomVisibility.distance(offsetY: listView.contentOffset.y, minOffsetY: -listView.contentInset.top, maxOffsetY: bottomOffset.y)
    }

    private var keyboardDragging: Bool {
        guard listView.isTracking else { return false }
        let keyboardTop = Self.layoutGuideStalls
            ? view.bounds.maxY + (notifiedKeyboardTop?.constant ?? 0)
            : view.keyboardLayoutGuide.layoutFrame.minY
        guard keyboardTop < view.bounds.maxY - 1 else { return false }
        return listView.panGestureRecognizer.location(in: view).y >= dockGuide.layoutFrame.minY
    }

    /// Insets from the header and the stack; content shorter than the space between them sits on the
    /// stack. Called in every layout pass, so inside the keyboard's animation when the keyboard moves the stack.
    private func updateInsets(pinsBottom: Bool = true) {
        guard view.bounds.height > 0 else { return }
        let bottom = heldBottom(live: bottomInset)
        let headerBottom = self.headerBottom
        let visible = view.bounds.height - headerBottom - bottom
        let top = max(headerBottom, headerBottom + visible - contentHeight)
        if foldHolding {
            holdFoldLine(top: top, bottom: bottom, headerBottom: headerBottom)
            return
        }
        let old = listView.contentInset
        let stackGrowth = insetStackHeight.map { stackHeight - $0 } ?? 0
        let bottomDelta = positionedInitially ? bottom - old.bottom - stackGrowth : 0
        insetStackHeight = stackHeight
        if old.top != top || old.bottom != bottom {
            if !listView.isTracking, !listView.isDecelerating, positionedInitially, abs(distanceFromBottom) < 2,
               surface.find?.currentMatch == nil {
                surface.following = true
            }
            listView.contentInset = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
            listView.verticalScrollIndicatorInsets = UIEdgeInsets(top: headerBottom, left: 0, bottom: bottom, right: 0)
        }
        guard !listView.isTracking else { return }
        if !positionedInitially, contentHeight > 0 || isEmpty {
            positionedInitially = true
            listView.contentOffset = bottomOffset
        } else if positionedInitially, surface.following {
            // A follow animation already heads for the bottom; otherwise the newest row rides the stack now.
            if pinsBottom, follow == nil, listView.contentOffset != bottomOffset { listView.contentOffset = bottomOffset }
        } else if positionedInitially {
            var offset = listView.contentOffset
            offset.y = min(max(-top, offset.y + bottomDelta), bottomOffset.y)
            if offset != listView.contentOffset { listView.contentOffset = offset }
        }
        lastOffsetY = listView.contentOffset.y
        updateJump()
    }

    /// After each layout pass of the list: content that grew under a reader on the newest row slides in.
    private func transcriptLaidOut() {
        let height = list.contentHeight
        guard abs(height - contentHeight) > 0.25 else { return }
        let grew = height - contentHeight
        contentHeight = height
        let appended = list.appended
        list.appended = false
        if foldHolding {
            updateInsets()
            return
        }
        let slides = positionedInitially && surface.following && !listView.isTracking && !listView.isDecelerating && grew > 0
            && grew < listView.bounds.height && !reducesMotion() && surface.find?.currentMatch == nil
        UIView.performWithoutAnimation { updateInsets(pinsBottom: !slides) }
        guard slides, surface.following else { return }
        let target = bottomOffset
        guard target.y - listView.contentOffset.y > 0.5 else { return }
        slide(to: target, appended: appended)
    }

    /// The follow animation: a streamed line over 0.15 s ease-in-out, a new row over 0.40 s on Telegram's
    /// append curve. The rows between where the list is and where it goes keep their nodes meanwhile.
    private func slide(to target: CGPoint, appended: Bool) {
        let duration: TimeInterval = appended ? 0.4 : 0.15
        let animator = appended
            ? UIViewPropertyAnimator(duration: duration, timingParameters: UICubicTimingParameters(
                controlPoint1: CGPoint(x: 0.38, y: 0.70), controlPoint2: CGPoint(x: 0.125, y: 1.0)))
            : UIViewPropertyAnimator(duration: duration, curve: .easeInOut)
        let from = listView.drawnRect
        if let followHold { listView.release(followHold) }
        followHold = listView.hold(from.union(CGRect(x: 0, y: target.y, width: from.width, height: from.height)))
        animator.addAnimations { [listView] in listView.contentOffset = target }
        animator.addCompletion { [weak self, weak animator] _ in
            guard let self, self.follow === animator else { return }
            self.follow = nil
            if let hold = self.followHold { self.listView.release(hold) }
            self.followHold = nil
            UIView.performWithoutAnimation { self.updateInsets() }
        }
        follow = animator
        animator.startAnimation()
    }

    /// The person grabbed the list mid-slide: it stays where it is drawn.
    private func stopFollow() {
        guard let animator = follow else { return }
        follow = nil
        animator.stopAnimation(false)
        animator.finishAnimation(at: .current)
        if let hold = followHold { listView.release(hold) }
        followHold = nil
    }

    // MARK: Disclosures

    func holdForDisclosure() {
        guard isViewLoaded, positionedInitially, !listView.isTracking else { return }
        stopFollow()
        foldHolding = true
        surface.following = false
        foldHoldCap?.cancel()
        foldHoldCap = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(ChatTranscriptController.foldHoldCapSeconds))
            guard !Task.isCancelled else { return }
            self?.endFoldHold()
        }
    }

    func endFoldHold(force: Bool = false) {
        guard foldHolding else { return }
        if !force, list.disclosuresPending {
            Task { @MainActor [weak self] in
                self?.list.reloadIfDisclosuresChanged()
                self?.endFoldHold()
            }
            return
        }
        foldHolding = false
        foldHoldCap?.cancel()
        foldHoldCap = nil
        view.setNeedsLayout()
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
        guard !listView.isTracking, !listView.isDecelerating, surface.find?.currentMatch == nil else { return }
        if abs(distanceFromBottom) < 2 { surface.following = true }
    }

    private func holdFoldLine(top: CGFloat, bottom: CGFloat, headerBottom: CGFloat) {
        let lowest = -top
        let highest = max(lowest, contentHeight + bottom - view.bounds.height)
        let y = listView.contentOffset.y
        let target = min(max(lowest, y), highest)
        if abs(target - y) > 0.5 {
            if UIAccessibility.isReduceMotionEnabled {
                listView.contentOffset.y = target
            } else {
                UIView.animate(springDuration: 0.35, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    self.listView.contentOffset.y = target
                }
            }
        }
        let insets = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        insetStackHeight = stackHeight
        if listView.contentInset != insets {
            listView.contentInset = insets
            listView.verticalScrollIndicatorInsets = UIEdgeInsets(top: headerBottom, left: 0, bottom: bottom, right: 0)
        }
        lastOffsetY = listView.contentOffset.y
        updateJump()
    }

    private func stackHeightFrame(_ height: CGFloat) {
        guard abs(stackHeight - height) > 0.01 else { return }
        stackHeight = height
        dockContainer?.interactiveHeight = height
        dockHeightConstraint?.constant = height
        view.setNeedsLayout()
        UIView.performWithoutAnimation { updateInsets() }
    }

    private var isDrawnAtOwnSize: Bool {
        guard let window = view.window, view.bounds.width > 0, view.bounds.height > 0 else { return false }
        let drawn = view.convert(view.bounds, to: window)
        return abs(drawn.width - view.bounds.width) < 0.5 && abs(drawn.height - view.bounds.height) < 0.5
    }

    private func externalMetricsChanged() {
        guard placement == .external, isViewLoaded else { return }
        if let maxY = surface.stackMaxY, !surface.composerFocused, isDrawnAtOwnSize {
            let rest = view.convert(CGPoint(x: 0, y: maxY), from: nil).y
            if externalRest != rest {
                externalRest = rest
                externalRestBottom?.constant = rest
                externalRestBottomMax?.constant = rest
                view.setNeedsLayout()
            }
            if let height = surface.stackHeight, height > 0, view.bounds.height > 0 {
                let resting = ChatRestingStack(height: height, bottomGap: view.bounds.height - rest)
                if surface.restingStack != resting { surface.restingStack = resting }
                AgentChatSurface.lastRestingStack = resting
            }
        } else if externalRest == nil {
            let stack = surface.placementStack
            let rest = view.bounds.height - stack.bottomGap
            if externalRestBottom?.constant != rest {
                externalRestBottom?.constant = rest
                externalRestBottomMax?.constant = rest
                view.setNeedsLayout()
            }
            if surface.drawnStackHeight == nil, abs(stackHeight - stack.height) > 0.01 {
                stackHeight = stack.height
                dockHeightConstraint?.constant = stack.height
            }
        }
    }

    // MARK: Keyboard

    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        // The keyboard moves the newest row with it: a slide in progress gives way.
        stopFollow()
        let top = notifiedTop(note)
        notifiedKeyboardTop?.constant = top - view.bounds.maxY
        view.setNeedsLayout()
        let remaining = UIView.inheritedAnimationDuration
        let layout = {
            self.view.layoutIfNeeded()
            if !Self.layoutGuideStalls, top < self.view.bounds.maxY - 40,
               self.view.keyboardLayoutGuide.layoutFrame.minY > top + 40 {
                Self.layoutGuideStalls = true
                self.keyboardPin?.isActive = false
                self.fallbackPin?.isActive = true
                self.view.setNeedsLayout()
                self.view.layoutIfNeeded()
            }
        }
        guard remaining > 0 else {
            layout()
            return
        }
        UIView.animate(withDuration: remaining, delay: 0, options: [.beginFromCurrentState]) { layout() }
    }

    private func notifiedTop(_ note: Notification) -> CGFloat {
        guard let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
              let window = view.window else { return view.bounds.maxY }
        let frame = view.convert(end, from: window.screen.coordinateSpace)
        guard frame.height > 0, frame.width >= view.bounds.width - 1, frame.maxY >= view.bounds.maxY - 1 else { return view.bounds.maxY }
        return min(view.bounds.maxY, frame.minY)
    }

    private func followDraggedKeyboard(_ on: Bool) {
        guard Self.layoutGuideStalls, on != (dragLink != nil) else { return }
        if on {
            let link = CADisplayLink(target: BLinkTarget { [weak self] _ in self?.draggedKeyboardFrame() }, selector: #selector(BLinkTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            dragLink = link
        } else {
            dragLink?.invalidate()
            dragLink = nil
        }
    }

    private func draggedKeyboardFrame() {
        guard listView.isTracking, let top = MobileKeyboardProbe().drawnTop(in: view.window) else { return }
        let local = view.convert(CGPoint(x: 0, y: top), from: nil).y
        let constant = min(local, view.bounds.maxY) - view.bounds.maxY
        guard let constraint = notifiedKeyboardTop, abs(constraint.constant - constant) > 0.01 else { return }
        constraint.constant = constant
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
    }

    // MARK: Tab grid zoom

    private func heldBottom(live: CGFloat) -> CGFloat {
        if placement == .external, surface.holdsTranscript, positionedInitially {
            zoomHold.hold(listView.contentInset.bottom)
        } else if zoomHold.held != nil {
            zoomHold.release()
        }
        followZoom(zoomHold.follows(live: live))
        return zoomHold.bottom(live: live)
    }

    private func followZoom(_ on: Bool) {
        guard on != (zoomLink != nil) else { return }
        if on {
            let link = CADisplayLink(target: BLinkTarget { [weak self] link in
                guard let self else { return link.invalidate() }
                self.zoomFrame()
            }, selector: #selector(BLinkTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            zoomLink = link
        } else {
            zoomLink?.invalidate()
            zoomLink = nil
        }
    }

    private func zoomFrame() {
        guard surface.holdsTranscript, let window = view.window, view.bounds.width > 0 else {
            followZoom(false)
            view.setNeedsLayout()
            return
        }
        let drawn = view.convert(view.bounds, to: window).width / view.bounds.width
        guard zoomHold.zoomed(drawnScale: drawn, cardScale: surface.zoomCardScale) else { return }
        UIView.performWithoutAnimation { updateInsets() }
    }

    // MARK: Taps

    let transcriptTap = UITapGestureRecognizer()

    @objc private func transcriptTapped(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, surface.composerFocused else { return }
        surface.composerFocused = false
    }

    @objc private func dockPanned(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .changed else { return }
        let t = pan.translation(in: view)
        if t.y > 14, t.y > abs(t.x) * 1.5 {
            surface.composerFocused = false
            view.endEditing(true)
            pan.isEnabled = false
            pan.isEnabled = true
        }
    }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        stopFollow()
        endFoldHold(force: true)
        followDraggedKeyboard(true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        followDraggedKeyboard(false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y
        if scrollView.isTracking { onUserScroll?(lastOffsetY - y) }
        lastOffsetY = y
        updateJump()
        let away = scrolledDistanceFromBottom > 80
        if foldHolding, !scrollView.isTracking { return }
        if scrollView.isTracking || scrollView.isDecelerating {
            surface.following = !away
        } else if !away, surface.find?.currentMatch == nil {
            surface.following = true
        }
    }

    private func updateJump() {
        let shown: Bool
        if isEmpty {
            jumpVisibility = JumpToBottomVisibility()
            shown = false
        } else {
            shown = jumpVisibility.update(offsetY: listView.contentOffset.y, minOffsetY: -listView.contentInset.top,
                                          maxOffsetY: bottomOffset.y, keyboardDragging: keyboardDragging)
        }
        guard surface.showJump != shown else { return }
        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.showJump = shown }
        jumpHost.view.isUserInteractionEnabled = shown
    }

    func scrollTranscript(toTop: Bool, animated: Bool) {
        listView.haltScrollMomentum()
        stopFollow()
        endFoldHold(force: true)
        surface.following = !toTop
        view.layoutIfNeeded()
        scroll(to: toTop ? CGPoint(x: 0, y: -listView.contentInset.top) : bottomOffset, animated: animated)
    }

    func scrollTranscript(toContentY y: CGFloat, animated: Bool) {
        listView.haltScrollMomentum()
        stopFollow()
        endFoldHold(force: true)
        surface.following = false
        view.layoutIfNeeded()
        let headerBottom = topInset ?? view.safeAreaInsets.top
        let wanted = y - headerBottom - ChatTranscriptController.findBarClearance
        let target = CGPoint(x: 0, y: min(max(-listView.contentInset.top, wanted), max(-listView.contentInset.top, bottomOffset.y)))
        scroll(to: target, animated: animated)
    }

    func applyDisplay(_ display: ChatDisplaySettings) {
        appliedDisplay = display
        let system = traitCollection.preferredContentSizeCategory
        let category = display.category(system: system)
        if category != appliedCategory {
            appliedCategory = category
            if let category {
                listView.traitOverrides.preferredContentSizeCategory = category
            } else if listView.traitOverrides.contains(UITraitPreferredContentSizeCategory.self) {
                listView.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            }
        }
        list.setColumnCap(display.fullWidth ? nil : ChatDisplaySettings.standardColumn)
    }

    private var appliedDisplay: ChatDisplaySettings?
    private var appliedCategory: UIContentSizeCategory?

    func readingTurn(among turnIDs: [String]) -> (index: Int, aboveTop: Bool)? {
        let headerBottom = topInset ?? view.safeAreaInsets.top
        let visibleTop = listView.contentOffset.y + headerBottom + ChatTranscriptController.findBarClearance
        var found: (Int, Bool)?
        for (index, id) in turnIDs.enumerated() {
            guard let top = list.index.top(of: "u-\(id)") else { continue }
            if top <= visibleTop + 1 { found = (index, top < visibleTop - 1) } else { break }
        }
        return found
    }

    func revealFindBlock(_ findBlock: String, position: Double, animated: Bool) {
        listView.haltScrollMomentum()
        let id = ChatTranscriptList.rowID(findBlock: findBlock)
        list.layOutNow(id)
        view.layoutIfNeeded()
        guard let top = list.index.top(of: id) else { return }
        let height = list.index.height(of: id) ?? 0
        scrollTranscript(toContentY: top + max(0, height * CGFloat(position) - 24), animated: animated)
    }

    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    /// A jump: a long one cuts to one screen short of the target, then springs over that last screen
    /// (0.4 s, no bounce). The rows of the whole way keep their nodes while it runs.
    private func scroll(to target: CGPoint, animated: Bool) {
        listView.haltScrollMomentum()
        guard animated, !reducesMotion() else {
            listView.contentOffset = target
            return
        }
        let screen = listView.bounds.height
        let distance = target.y - listView.contentOffset.y
        if abs(distance) > screen * 1.5 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            listView.contentOffset = CGPoint(x: 0, y: target.y - (distance > 0 ? screen : -screen))
            listView.layoutIfNeeded()
            CATransaction.commit()
        }
        let from = listView.visibleRect
        if let jumpHold { listView.release(jumpHold) }
        let hold = listView.hold(from.union(CGRect(x: 0, y: target.y, width: from.width, height: from.height)))
        jumpHold = hold
        UIView.animate(springDuration: 0.4, bounce: 0, initialSpringVelocity: 0, delay: 0, options: [.allowUserInteraction]) {
            self.listView.contentOffset = target
        } completion: { [weak self] _ in
            guard let self, self.jumpHold == hold else { return }
            self.listView.release(hold)
            self.jumpHold = nil
        }
    }

    // MARK: ChatBenchProbe

    var benchScrollView: UIScrollView? { listView }

    /// The rows drawn this frame. Rule: a node whose pixels have not landed yet (`BRowNode.hasContents`
    /// false) is left out, so the bench's hole meter counts a blank row as the hole it is, never as a row.
    func benchVisibleRows(in window: UIWindow) -> [ChatBenchRow] {
        let visible = listView.drawnRect
        return listView.nodes.compactMap { id, node -> ChatBenchRow? in
            guard !node.isHidden, node.hasContents, node.frame.intersects(visible) else { return nil }
            return ChatBenchRow(id: id, frame: ChatBenchRows.drawnFrame(node, in: window))
        }.sorted { $0.frame.minY < $1.frame.minY }
    }

    /// Engine B's own counts, cumulative (the recorder reports each phase's delta): main-thread work
    /// (`syncLayouts`: rows laid out on the main thread; `spotDraws`: rows drawn there because they
    /// reached the screen with no pixels), work done off it (`asyncLayouts`, `asyncDraws`), the rows
    /// drawn before the chat opened (`primed`), and from the frame log, the frames that showed a row
    /// with no pixels (`blankFrames`, `blankRows`) or with no node (`missingRows`).
    var benchCounters: [String: Double] {
        let rows = list.rows
        var counters: [String: Double] = [
            "syncLayouts": Double(rows.syncLayouts), "spotDraws": Double(rows.spotDraws),
            "asyncLayouts": Double(rows.asyncLayouts), "asyncDraws": Double(rows.asyncDraws), "primed": Double(rows.primed),
            "evictions": Double(rows.evictions), "mainDrawMs": rows.mainDrawMs.rounded(),
            "reloadMs": list.reloadMs.rounded(), "reloads": Double(list.reloads), "slowReloads": Double(list.slowReloads),
            "hostedMeasureMs": list.hostedMeasureMs.rounded(), "hostedMeasures": Double(list.hostedMeasures),
            "landedMs": list.landedMs.rounded(), "layoutMs": listView.layoutMs.rounded(), "slowLayouts": Double(listView.slowLayouts),
        ]
        #if DEBUG
        if let frameLog {
            counters["frames"] = Double(frameLog.frames)
            counters["blankFrames"] = Double(frameLog.blankFrames)
            counters["blankRows"] = Double(frameLog.blankRows)
            counters["missingRows"] = Double(frameLog.missingRows)
        }
        #endif
        return counters
    }

    // MARK: Frame log

    #if DEBUG
    /// Rows on screen this frame with nothing drawn, and rows on screen with no node (the frame log).
    func blankAudit() -> (rows: Int, blank: Int, missing: Int, offset: CGFloat) {
        let visible = listView.drawnRect.inset(by: UIEdgeInsets(top: listView.adjustedContentInset.top, left: 0,
                                                                bottom: listView.adjustedContentInset.bottom, right: 0))
        let range = list.index.rows(from: visible.minY, to: visible.maxY)
        var blank = 0, missing = 0
        for row in range {
            guard let node = listView.node(for: list.index.ids[row]), !node.isHidden else {
                missing += 1
                continue
            }
            if !node.hasContents { blank += 1 }
        }
        return (range.count, blank, missing, visible.minY)
    }

    var counters: [String: Int] {
        ["syncLayouts": list.rows.syncLayouts, "spotDraws": list.rows.spotDraws, "asyncLayouts": list.rows.asyncLayouts,
         "asyncDraws": list.rows.asyncDraws, "primed": list.rows.primed, "pending": list.rows.pendingCount, "nodes": listView.nodes.count]
    }
    #endif
}

/// A display link's target that does not retain its owner.
@MainActor
final class BLinkTarget: NSObject {
    private let action: (CADisplayLink) -> Void
    init(_ action: @escaping (CADisplayLink) -> Void) { self.action = action }
    @objc func tick(_ link: CADisplayLink) { action(link) }
}

/// The transcript's end-editing tap runs beside the rows' own taps and never takes a touch on a text input.
private final class BTapDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor static let shared = BTapDelegate()
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current is UITextInput { return false }
            view = current.superview
        }
        return true
    }
}

private final class BSimultaneousDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor static let shared = BSimultaneousDelegate()
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// The workspace page's iOS 26 top fade (as the current engine's).
@MainActor
final class BTopFade: UIView {
    private static let tail: CGFloat = 18
    override class var layerClass: AnyClass { CAGradientLayer.self }
    private var gradient: CAGradientLayer? { layer as? CAGradientLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: BTopFade, _: UITraitCollection) in view.updateColors() }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let solid = max(0, bounds.height - Self.tail) / max(bounds.height, 1)
        gradient?.locations = [0, NSNumber(value: Double(solid)), 1]
    }

    var ground: UIColor? {
        didSet { if ground != oldValue { updateColors() } }
    }

    private func updateColors() {
        let color = (ground ?? UIColor(Color.cmuxMobileBackground)).resolvedColor(with: traitCollection)
        gradient?.colors = [color.cgColor, color.cgColor, color.withAlphaComponent(0).cgColor]
    }
}

/// SwiftUI wrapper for engine B (`chat.engine` = B).
struct EngineBTranscript: UIViewControllerRepresentable {
    let context: ChatEngineContext

    init(_ context: ChatEngineContext) { self.context = context }

    func makeUIViewController(context: Context) -> BTranscriptController {
        let engine = self.context
        let controller = BTranscriptController(context: engine)
        controller.topInset = engine.topInset
        controller.onUserScroll = engine.onUserScroll
        controller.isEmpty = !engine.store.hasTurns
        controller.update(store: engine.store, empty: engine.empty, dock: engine.dock, jump: engine.jump)
        engine.configureRows(controller.rowContext)
        return controller
    }

    func updateUIViewController(_ controller: BTranscriptController, context: Context) {
        let engine = self.context
        controller.topInset = engine.topInset
        controller.onUserScroll = engine.onUserScroll
        _ = (engine.surface.stackHeight, engine.surface.stackMaxY, engine.surface.composerFocused, engine.surface.showJump)
        controller.isEmpty = !engine.store.hasTurns
        controller.update(store: engine.store, empty: engine.empty, dock: engine.dock, jump: engine.jump)
        engine.configureRows(controller.rowContext)
        controller.applyDisplay(ChatDisplayPreferences.shared.settings(for: engine.store.summary))
        controller.applyChatLook(CmuxMobileChatLook.current)
    }
}

#if DEBUG
/// Every display frame, the rows on screen with nothing drawn (`blank`) and with no node (`missing`),
/// and a summary line in the app log each second (`ENGINE-B-FRAMES ...`, cumulative). The proof that a
/// fling never shows a blank row. On in every bench run (counts only); `CMUX_ENGINE_B_FRAMELOG=1` (or
/// `-cmux-engine-b-framelog`) also writes each frame to `Documents/engine-b-frames.jsonl`.
@MainActor
final class BFrameLog {
    static var writesFrames: Bool {
        ProcessInfo.processInfo.environment["CMUX_ENGINE_B_FRAMELOG"] == "1" || CommandLine.arguments.contains("-cmux-engine-b-framelog")
    }

    static var isEnabled: Bool { writesFrames || ChatBenchSettings.shared.enabled }

    private weak var owner: BTranscriptController?
    private var link: CADisplayLink?
    private var handle: FileHandle?
    private(set) var frames = 0
    private(set) var blankFrames = 0
    private(set) var blankRows = 0
    private(set) var missingRows = 0
    private var lastSummary = CACurrentMediaTime()
    private let start = CACurrentMediaTime()

    init(owner: BTranscriptController) {
        self.owner = owner
        if Self.writesFrames, let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let url = documents.appendingPathComponent("engine-b-frames.jsonl")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
        }
        let link = CADisplayLink(target: BLinkTarget { [weak self] link in
            guard let self else { return link.invalidate() }
            self.tick(link)
        }, selector: #selector(BLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            try? handle?.close()
            return
        }
        // The pager keeps neighbour chats loaded: only the transcript on screen counts.
        if ChatBenchSettings.shared.enabled, let probe = ChatBench.probe, probe !== owner { return }
        let audit = owner.blankAudit()
        frames += 1
        blankRows += audit.blank
        missingRows += audit.missing
        if audit.blank + audit.missing > 0 { blankFrames += 1 }
        if let handle {
            let line = String(format: "{\"t\":%.4f,\"offset\":%.1f,\"rows\":%d,\"blank\":%d,\"missing\":%d}\n",
                              link.timestamp - start, audit.offset, audit.rows, audit.blank, audit.missing)
            try? handle.write(contentsOf: Data(line.utf8))
        }
        let now = CACurrentMediaTime()
        if now - lastSummary >= 1 {
            lastSummary = now
            let counters = owner.counters.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            let summary = "ENGINE-B-FRAMES frames=\(frames) blankFrames=\(blankFrames) blankRows=\(blankRows) missingRows=\(missingRows) \(counters)"
            NSLog("%@", summary as NSString)
        }
    }
}
#endif
#endif

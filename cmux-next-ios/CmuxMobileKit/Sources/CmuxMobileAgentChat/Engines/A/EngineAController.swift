#if os(iOS)
import CmuxMobileDesign
import CmuxMobileSupport
import QuartzCore
import SwiftUI
import UIKit

/// Engine A's screen: the transcript (``EngineAList``) anchored to the bottom by its insets (no
/// inverted transform), with the composer docked to the keyboard layout guide, as the current
/// engine's controller does it (`ChatTranscriptController`, whose rules this keeps):
///
/// - The composer's bottom rides the keyboard (8 pt above it, or above the bottom safe area), so UIKit
///   moves it in the keyboard's own animation and with the finger during an interactive dismissal.
/// - The transcript's bottom inset is the composer's top, set in the same layout pass. A reader on the
///   newest row stays there (the offset moves with the inset); a reader scrolled up keeps what they
///   see. Short content sits on the composer.
/// - Jump to bottom always animates: a long jump cuts to one screen short (every row there already has
///   its real height, so the cut lands exactly) and springs the last screen.
@MainActor
final class EngineAController: UIViewController, UIScrollViewDelegate, ChatTranscriptScrolling, ChatBenchProbe {
    let placement: ChatDockPlacement
    let surface: AgentChatSurface
    var topInset: CGFloat? { didSet { if oldValue != topInset { view.setNeedsLayout() } } }
    var onUserScroll: ((CGFloat) -> Void)?

    let list: EngineAList
    private var scrollView: EngineACollectionView { list.collectionView }
    private let topShelf = UIView()
    let emptyHost: UIHostingController<AnyView>
    private var dockHost: UIHostingController<AnyView>?
    private var dockContainer: PassthroughView?
    private var jumpHost: UIHostingController<AnyView>?
    private let dockGuide = UILayoutGuide()
    let openArea = UILayoutGuide()
    private var openAreaTop: NSLayoutConstraint?
    private var dockHeightConstraint: NSLayoutConstraint?
    private var externalRestBottom: NSLayoutConstraint?
    private var externalRestBottomMax: NSLayoutConstraint?
    private var keyboardPin: NSLayoutConstraint?
    private var fallbackPin: NSLayoutConstraint?
    private let notifiedKeyboard = UILayoutGuide()
    private var notifiedKeyboardTop: NSLayoutConstraint?
    private static var layoutGuideStalls = false
    private var stackHeight: CGFloat = 96
    private var insetStackHeight: CGFloat?
    private var positionedInitially = false
    private var shownIdentity: ObjectIdentifier?
    private var lastOffsetY: CGFloat = 0
    private var jumpVisibility: JumpToBottomVisibility
    private var externalRest: CGFloat?
    private var foldHolding = false
    private var foldHoldCap: Task<Void, Never>?
    private var zoomHold = TranscriptZoomHold()
    private var zoomLink: CADisplayLink?
    private var dragLink: CADisplayLink?
    private var appliedDisplay: ChatDisplaySettings?
    private var appliedCategory: UIContentSizeCategory?

    static let dockHostHeight: CGFloat = 640
    static let jumpHostSize: CGFloat = 44
    static let dockGap: CGFloat = 8
    static let contentGap: CGFloat = 8
    static let findBarClearance: CGFloat = 64

    /// Reduce Motion (tests set it).
    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    init(context: ChatEngineContext) {
        placement = context.placement
        surface = context.surface
        list = EngineAList(store: context.store, surface: context.surface)
        emptyHost = UIHostingController(rootView: context.empty)
        if context.dock != nil { dockHost = UIHostingController(rootView: AnyView(EmptyView())) }
        jumpHost = UIHostingController(rootView: context.jump)
        jumpVisibility = JumpToBottomVisibility(isShown: context.surface.showJump)
        shownIdentity = ObjectIdentifier(context.store)
        super.init(nibName: nil, bundle: nil)
        topInset = context.topInset
        onUserScroll = context.onUserScroll
        if let dock = context.dock { dockHost?.rootView = Self.measuring(dock) }
        list.contentChanged = { [weak self] in self?.contentChanged() }
        list.readerTop = { [weak self] in self?.readerTop ?? 0 }
        list.readerMovesExpected = { [weak self] in
            guard let self else { return false }
            return self.scrollingToBottom || self.foldHolding || self.scrollView.layer.animationKeys()?.isEmpty == false
        }
        list.collectionView.didLayout = { [weak self] in self?.transcriptLaidOut() }
        list.context.foldHold = TranscriptFoldHold(
            begin: { [weak self] in self?.holdForDisclosure() },
            end: { [weak self] in self?.endFoldHold() },
            swap: { [weak self] in self?.list.showSettlingRows() },
            resize: { [weak self] in self?.list.resizeForFold() }
        )
        context.configureRows(list.context)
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

    /// The hosted views observe the store and surface themselves; a different store (the tab's session
    /// was replaced) sets the roots again.
    func update(_ context: ChatEngineContext) {
        topInset = context.topInset
        onUserScroll = context.onUserScroll
        let identity = ObjectIdentifier(context.store)
        if let shown = shownIdentity, shown != identity {
            endFoldHold(force: true)
            list.show(store: context.store)
            context.configureRows(list.context)
            emptyHost.rootView = context.empty
            if let dock = context.dock { dockHost?.rootView = Self.measuring(dock) }
            jumpHost?.rootView = context.jump
            positionedInitially = false
            surface.following = true
        }
        shownIdentity = identity
        jumpHost?.view.isUserInteractionEnabled = surface.showJump
        if placement == .external { externalMetricsChanged() }
    }

    func applyChatLook(_ look: CmuxMobileChatLook?) {
        loadViewIfNeeded()
        let background: UIColor = look == nil ? .cmuxMobileBackground : .clear
        if scrollView.backgroundColor != background { scrollView.backgroundColor = background }
        let style = look?.interfaceStyle ?? .unspecified
        if overrideUserInterfaceStyle != style { overrideUserInterfaceStyle = style }
    }

    var isEmpty = false {
        didSet {
            guard oldValue != isEmpty, isViewLoaded else { return }
            emptyHost.view.isHidden = !isEmpty
            view.setNeedsLayout()
            if isEmpty { updateJump() }
        }
    }

    // MARK: View

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.keyboardLayoutGuide.followsUndockedKeyboard = false
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        view.addLayoutGuide(dockGuide)
        view.addLayoutGuide(openArea)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: EngineAController, _: UITraitCollection) in
            if let display = controller.appliedDisplay { controller.applyDisplay(display) }
        }
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.keyboardDismissMode = .interactive
        scrollView.alwaysBounceVertical = true
        scrollView.backgroundColor = .cmuxMobileBackground
        scrollView.topEdgeEffect.style = .soft
        list.scrollDelegate = self
        transcriptTap.addTarget(self, action: #selector(transcriptTapped(_:)))
        transcriptTap.cancelsTouchesInView = false
        transcriptTap.delegate = EngineATapDelegate.shared
        scrollView.addGestureRecognizer(transcriptTap)
        view.addSubview(scrollView)
        setContentScrollView(scrollView, for: .top)

        if placement == .external {
            topShelf.isUserInteractionEnabled = false
            view.addSubview(topShelf)
            let topEdge = UIScrollEdgeElementContainerInteraction()
            topEdge.scrollView = scrollView
            topEdge.edge = .top
            topShelf.addInteraction(topEdge)
        }

        for host in [emptyHost] + [dockHost, jumpHost].compactMap({ $0 }) {
            addChild(host)
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.translatesAutoresizingMaskIntoConstraints = false
        }
        emptyHost.sizingOptions = [.intrinsicContentSize]
        view.addSubview(emptyHost.view)
        emptyHost.view.isUserInteractionEnabled = false
        emptyHost.view.isHidden = !isEmpty

        let openTop = openArea.topAnchor.constraint(equalTo: view.topAnchor)
        openAreaTop = openTop
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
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

        let pin = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Self.dockGap)
        pin.isActive = !Self.layoutGuideStalls
        keyboardPin = pin
        view.addLayoutGuide(notifiedKeyboard)
        let notifiedTop = notifiedKeyboard.topAnchor.constraint(equalTo: view.bottomAnchor)
        notifiedKeyboardTop = notifiedTop
        let fallback = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: notifiedKeyboard.topAnchor, constant: -Self.dockGap)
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
            let rest = dock.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.dockGap)
            rest.priority = .defaultLow
            NSLayoutConstraint.activate([
                hosted.topAnchor.constraint(equalTo: dock.topAnchor),
                hosted.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
                hosted.leadingAnchor.constraint(equalTo: dock.leadingAnchor),
                hosted.trailingAnchor.constraint(equalTo: dock.trailingAnchor),
                dock.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                dock.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                dock.heightAnchor.constraint(equalToConstant: Self.dockHostHeight),
                dock.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.dockGap),
                rest,
                height,
                dockGuide.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
            ])
            let pan = UIPanGestureRecognizer(target: self, action: #selector(dockPanned(_:)))
            pan.cancelsTouchesInView = false
            pan.delegate = EngineAPanDelegate.shared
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

        if let jump = jumpHost?.view {
            view.addSubview(jump)
            jump.isUserInteractionEnabled = surface.showJump
            NSLayoutConstraint.activate([
                jump.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                jump.bottomAnchor.constraint(equalTo: dockGuide.topAnchor, constant: -8),
                jump.widthAnchor.constraint(equalToConstant: Self.jumpHostSize),
                jump.heightAnchor.constraint(equalToConstant: Self.jumpHostSize),
            ])
        }
        for host in [emptyHost] + [dockHost, jumpHost].compactMap({ $0 }) { host.didMove(toParent: self) }

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        surface.scroller = self
        surface.stackHeightFrame = { [weak self] in self?.stackHeightFrame($0) }
        if let height = surface.drawnStackHeight { stackHeightFrame(height) }
        if placement == .external { externalMetricsChanged() }
        // The chat engines bench measures the transcript from its first frame, under the push.
        ChatBench.attach(self)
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

    private var keyboardPinApplies: Bool {
        let frame = view.keyboardLayoutGuide.layoutFrame
        return frame.width >= view.bounds.width - 1 && frame.maxY >= view.bounds.maxY - 1
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        list.environmentChanged()
        if let pin = keyboardPin, !Self.layoutGuideStalls, pin.isActive != keyboardPinApplies {
            pin.isActive = keyboardPinApplies
            view.setNeedsLayout()
            view.layoutIfNeeded()
            return
        }
        if placement == .external, externalRest == nil { externalMetricsChanged() }
        let top = headerBottom
        if openAreaTop?.constant != top { openAreaTop?.constant = top }
        updateStackCeiling(headerBottom: top)
        scrollView.edgeTopInset = top
        if placement == .external {
            let chrome = CGRect(x: 0, y: 0, width: view.bounds.width, height: top)
            if topShelf.frame != chrome { topShelf.frame = chrome }
        }
        let padding = max(0, dockGuide.layoutFrame.height + Self.dockGap)
        if abs(view.keyboardLayoutGuide.keyboardDismissPadding - padding) > 0.5 {
            view.keyboardLayoutGuide.keyboardDismissPadding = padding
        }
        updateInsets()
    }

    // MARK: Insets and position

    private var headerBottom: CGFloat {
        var top = max(topInset ?? 0, view.safeAreaInsets.top)
        if let window = view.window {
            top = max(top, view.convert(CGPoint(x: 0, y: window.safeAreaInsets.top), from: window).y)
        }
        if placement == .owned, let navigation = navigationController, !navigation.isNavigationBarHidden {
            let bar = navigation.navigationBar
            top = max(top, view.convert(bar.bounds, from: bar).maxY)
        }
        return max(0, top)
    }

    /// The top of what the reader sees, under the header, in content y.
    var readerTop: CGFloat { scrollView.contentOffset.y + scrollView.contentInset.top }

    private func updateStackCeiling(headerBottom: CGFloat) {
        guard view.window != nil else { return }
        var top = headerBottom + Self.contentGap
        if let dock = dockContainer { top = max(top, dock.frame.minY) }
        let ceiling = view.convert(CGPoint(x: 0, y: top), to: nil).y
        if surface.stackCeiling.map({ abs($0 - ceiling) > 0.5 }) ?? true { surface.stackCeiling = ceiling }
    }

    private var contentHeight: CGFloat { list.geometry.contentHeight }

    private var bottomInset: CGFloat {
        max(0, view.bounds.maxY - (dockGuide.layoutFrame.maxY - stackHeight)) + Self.contentGap
    }

    private var bottomOffset: CGPoint {
        let inset = scrollView.contentInset
        return CGPoint(x: 0, y: max(-inset.top, contentHeight + inset.bottom - view.bounds.height))
    }

    private var distanceFromBottom: CGFloat { bottomOffset.y - scrollView.contentOffset.y }

    private var scrolledDistanceFromBottom: CGFloat {
        JumpToBottomVisibility.distance(offsetY: scrollView.contentOffset.y,
                                        minOffsetY: -scrollView.contentInset.top, maxOffsetY: bottomOffset.y)
    }

    private var keyboardDragging: Bool {
        guard scrollView.isTracking else { return false }
        let keyboardTop = Self.layoutGuideStalls
            ? view.bounds.maxY + (notifiedKeyboardTop?.constant ?? 0)
            : view.keyboardLayoutGuide.layoutFrame.minY
        guard keyboardTop < view.bounds.maxY - 1 else { return false }
        return scrollView.panGestureRecognizer.location(in: view).y >= dockGuide.layoutFrame.minY
    }

    /// Insets from the header and the stack; content shorter than the space between them sits on the
    /// stack. In every layout pass, so inside the keyboard's animation when the keyboard moves.
    private func updateInsets() {
        guard view.bounds.height > 0 else { return }
        let bottom = heldBottom(live: bottomInset)
        let headerBottom = self.headerBottom
        let visible = view.bounds.height - headerBottom - bottom
        let top = max(headerBottom, headerBottom + visible - contentHeight)
        if foldHolding {
            holdFoldLine(top: top, bottom: bottom, headerBottom: headerBottom)
            return
        }
        let old = scrollView.contentInset
        let stackGrowth = insetStackHeight.map { stackHeight - $0 } ?? 0
        let bottomDelta = positionedInitially ? bottom - old.bottom - stackGrowth : 0
        insetStackHeight = stackHeight
        if old.top != top || old.bottom != bottom {
            if !scrollView.isTracking, !scrollView.isDecelerating, positionedInitially, abs(distanceFromBottom) < 2,
               surface.find?.currentMatch == nil {
                surface.following = true
            }
            scrollView.contentInset = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
            scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: headerBottom, left: 0, bottom: bottom, right: 0)
        }
        guard !scrollView.isTracking else { return }
        if !positionedInitially, contentHeight > 0 || isEmpty {
            positionedInitially = true
            scrollView.contentOffset = bottomOffset
        } else if positionedInitially, surface.following {
            if scrollView.contentOffset != bottomOffset, !scrollingToBottom { scrollView.contentOffset = bottomOffset }
        } else if positionedInitially {
            var offset = scrollView.contentOffset
            offset.y = min(max(-top, offset.y + bottomDelta), bottomOffset.y)
            if offset != scrollView.contentOffset { scrollView.contentOffset = offset }
        }
        lastOffsetY = scrollView.contentOffset.y
        updateJump()
    }

    /// The geometry changed outside a layout pass (a row streamed, a page landed, a height arrived):
    /// the content is placed against the stack in this same turn.
    private func contentChanged() {
        guard isViewLoaded else { return }
        if foldHolding { updateInsets() } else { UIView.performWithoutAnimation { updateInsets() } }
    }

    private var laidOutHeight: CGFloat = 0

    private func transcriptLaidOut() {
        let height = contentHeight
        guard abs(height - laidOutHeight) > 0.25 else { return }
        laidOutHeight = height
        contentChanged()
    }

    // MARK: Disclosures

    func holdForDisclosure() {
        guard isViewLoaded, positionedInitially, !scrollView.isTracking else { return }
        foldHolding = true
        surface.following = false
        foldHoldCap?.cancel()
        foldHoldCap = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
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
        guard !scrollView.isTracking, !scrollView.isDecelerating, surface.find?.currentMatch == nil else { return }
        if abs(distanceFromBottom) < 2 { surface.following = true }
    }

    private func holdFoldLine(top: CGFloat, bottom: CGFloat, headerBottom: CGFloat) {
        let lowest = -top
        let highest = max(lowest, contentHeight + bottom - view.bounds.height)
        let y = scrollView.contentOffset.y
        let target = min(max(lowest, y), highest)
        if abs(target - y) > 0.5 {
            if reducesMotion() {
                scrollView.contentOffset.y = target
            } else {
                UIView.animate(springDuration: 0.35, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    self.scrollView.contentOffset.y = target
                }
            }
        }
        let insets = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        insetStackHeight = stackHeight
        if scrollView.contentInset != insets {
            scrollView.contentInset = insets
            scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: headerBottom, left: 0, bottom: bottom, right: 0)
        }
        lastOffsetY = scrollView.contentOffset.y
        updateJump()
    }

    // MARK: Stack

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

    /// The chat the reader sees: its view covers the window's centre (not a tab beside it).
    private var isCentredInWindow: Bool {
        guard let window = view.window else { return false }
        let frame = view.convert(view.bounds, to: window)
        return frame.contains(CGPoint(x: window.bounds.midX, y: window.bounds.midY))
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
                // The shared resting stack (in defaults) is the tab on screen's. The tab pager keeps its
                // neighbours' chats laid out beside it, and a neighbour whose stack differs (a running
                // turn's Stop button) wrote its own: each write posts a defaults change, SwiftUI updates
                // every chat, and the two tabs wrote in turn without end.
                if isCentredInWindow { AgentChatSurface.lastRestingStack = resting }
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
        guard remaining > 0 else { return layout() }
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
            let link = CADisplayLink(target: EngineALinkTarget { [weak self] in self?.draggedKeyboardFrame() },
                                     selector: #selector(EngineALinkTarget.tick))
            link.add(to: .main, forMode: .common)
            dragLink = link
        } else {
            dragLink?.invalidate()
            dragLink = nil
        }
    }

    private func draggedKeyboardFrame() {
        guard scrollView.isTracking, let top = MobileKeyboardProbe().drawnTop(in: view.window) else { return }
        let local = view.convert(CGPoint(x: 0, y: top), from: nil).y
        let constant = min(local, view.bounds.maxY) - view.bounds.maxY
        guard let constraint = notifiedKeyboardTop, abs(constraint.constant - constant) > 0.01 else { return }
        constraint.constant = constant
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
    }

    // MARK: Tab grid zoom

    private func heldBottom(live: CGFloat) -> CGFloat {
        if placement == .external, surface.holdsTranscript, positionedInitially {
            zoomHold.hold(scrollView.contentInset.bottom)
        } else if zoomHold.held != nil {
            zoomHold.release()
        }
        followZoom(zoomHold.follows(live: live))
        return zoomHold.bottom(live: live)
    }

    private func followZoom(_ on: Bool) {
        guard on != (zoomLink != nil) else { return }
        if on {
            let link = CADisplayLink(target: EngineALinkTarget { [weak self] in self?.zoomFrame() },
                                     selector: #selector(EngineALinkTarget.tick))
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
        scrollingToBottom = false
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
        if scrollingToBottom { return }
        let away = scrolledDistanceFromBottom > 80
        if foldHolding, !scrollView.isTracking { return }
        if scrollView.isTracking || scrollView.isDecelerating {
            surface.following = !away
        } else if !away, surface.find?.currentMatch == nil {
            surface.following = true
        }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollingToBottom = false
    }

    private func updateJump() {
        let shown: Bool
        if isEmpty {
            jumpVisibility = JumpToBottomVisibility()
            shown = false
        } else {
            shown = jumpVisibility.update(offsetY: scrollView.contentOffset.y, minOffsetY: -scrollView.contentInset.top,
                                          maxOffsetY: bottomOffset.y, keyboardDragging: keyboardDragging)
        }
        guard surface.showJump != shown else { return }
        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.showJump = shown }
        jumpHost?.view.isUserInteractionEnabled = shown
    }

    /// A jump to the bottom is on its way: layout passes on its spring do not pin the offset (the
    /// spring carries it), and scrolls on it do not change following.
    private var scrollingToBottom = false

    func scrollTranscript(toTop: Bool, animated: Bool) {
        scrollView.haltScrollMomentum()
        endFoldHold(force: true)
        surface.following = !toTop
        view.layoutIfNeeded()
        scroll(to: toTop ? CGPoint(x: 0, y: -scrollView.contentInset.top) : bottomOffset, animated: animated, toBottom: !toTop)
    }

    func scrollTranscript(toContentY y: CGFloat, animated: Bool) {
        scrollView.haltScrollMomentum()
        endFoldHold(force: true)
        surface.following = false
        view.layoutIfNeeded()
        let headerBottom = topInset ?? view.safeAreaInsets.top
        let wanted = y - headerBottom - Self.findBarClearance
        let target = CGPoint(x: 0, y: min(max(-scrollView.contentInset.top, wanted), max(-scrollView.contentInset.top, bottomOffset.y)))
        scroll(to: target, animated: animated, toBottom: false)
    }

    func revealFindBlock(_ findBlock: String, position: Double, animated: Bool) {
        scrollView.haltScrollMomentum()
        let id = ChatTranscriptList.rowID(findBlock: findBlock)
        list.layOutNow(id)
        view.layoutIfNeeded()
        guard let top = list.geometry.top(of: id) else { return }
        let height = list.geometry.height(of: id) ?? 0
        scrollTranscript(toContentY: top + max(0, height * CGFloat(position) - 24), animated: animated)
    }

    func readingTurn(among turnIDs: [String]) -> (index: Int, aboveTop: Bool)? {
        let headerBottom = topInset ?? view.safeAreaInsets.top
        let visibleTop = scrollView.contentOffset.y + headerBottom + Self.findBarClearance
        var found: (Int, Bool)?
        for (index, id) in turnIDs.enumerated() {
            guard let top = list.geometry.top(of: "u-\(id)") else { continue }
            if top <= visibleTop + 1 { found = (index, top < visibleTop - 1) } else { break }
        }
        return found
    }

    /// Every jump animates. A long one cuts to one screen short first (rows there already have their
    /// real heights, so the cut is exact and nothing pops), then springs the last screen. Reduce
    /// Motion cross-fades to the target instead of moving.
    private func scroll(to target: CGPoint, animated: Bool, toBottom: Bool) {
        scrollView.haltScrollMomentum()
        guard animated else {
            scrollView.contentOffset = target
            return
        }
        if reducesMotion() {
            UIView.transition(with: scrollView, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.scrollView.contentOffset = target
                self.scrollView.layoutIfNeeded()
            }
            return
        }
        let screen = scrollView.bounds.height
        let distance = target.y - scrollView.contentOffset.y
        if abs(distance) > screen * 1.5 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrollView.contentOffset = CGPoint(x: 0, y: target.y - (distance > 0 ? screen : -screen))
            scrollView.layoutIfNeeded()
            CATransaction.commit()
        }
        scrollingToBottom = toBottom
        // Critically damped, 0.3 s response: the push's and the keyboard's curve; lands in about 400 ms.
        UIView.animate(springDuration: 0.3, bounce: 0, options: [.allowUserInteraction]) {
            self.scrollView.contentOffset = target
        } completion: { [weak self] _ in
            guard let self, self.scrollingToBottom else { return }
            self.scrollingToBottom = false
            // Rows that streamed in during the spring: the bottom is where it is now.
            if self.surface.following, self.scrollView.contentOffset != self.bottomOffset {
                UIView.animate(springDuration: 0.25, bounce: 0) { self.scrollView.contentOffset = self.bottomOffset }
            }
        }
    }

    // MARK: Display

    func applyDisplay(_ display: ChatDisplaySettings) {
        appliedDisplay = display
        let system = traitCollection.preferredContentSizeCategory
        let category = display.category(system: system)
        if category != appliedCategory {
            appliedCategory = category
            if let category {
                scrollView.traitOverrides.preferredContentSizeCategory = category
            } else if scrollView.traitOverrides.contains(UITraitPreferredContentSizeCategory.self) {
                scrollView.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            }
        }
        list.setColumnCap(display.fullWidth ? nil : ChatDisplaySettings.standardColumn)
    }

    // MARK: ChatBenchProbe

    var benchScrollView: UIScrollView? { scrollView }

    /// Engine A's own account: store reloads, snapshot applies (structure changes), rows weighed,
    /// rows whose real height was made in a layout pass because they came into view before their
    /// off-main layout landed (`settledNow`: the main-thread fallback), anchor corrections, and the
    /// main thread's time in reloads.
    var benchCounters: [String: Double] {
        [
            "reloads": Double(list.reloads),
            "snapshotApplies": Double(list.snapshotApplies),
            "rowsWeighed": Double(list.rowsWeighed),
            "settledInLayout": Double(list.settledNow),
            "anchorMoves": Double(list.anchorMoves),
            "reloadMs": Double(list.reloadTime.components.attoseconds) / 1e15 + Double(list.reloadTime.components.seconds) * 1000,
            "readerMoves": Double(list.readerMoves),
            "readerMoveMaxPt": Double(list.readerMoveMaxPt),
            "readerMoveSumPt": Double(list.readerMoveSumPt),
            "readerMoveCause": Double(list.readerMoveCause),
        ]
    }

    func benchVisibleRows(in window: UIWindow) -> [ChatBenchRow] {
        scrollView.indexPathsForVisibleItems.sorted().compactMap { indexPath in
            guard let id = list.geometry.id(at: indexPath), let cell = scrollView.cellForItem(at: indexPath) else { return nil }
            return ChatBenchRow(id: id, frame: ChatBenchRows.drawnFrame(cell, in: window))
        }
    }
}

/// A display link's target that does not retain its owner.
@MainActor
private final class EngineALinkTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func tick() { action() }
}

/// The transcript's end-editing tap runs beside the rows' own taps and never takes a touch on a text
/// input in a row.
private final class EngineATapDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor static let shared = EngineATapDelegate()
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

/// Lets the composer's swipe-down recognizer run beside the text view's own.
private final class EngineAPanDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor static let shared = EngineAPanDelegate()
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// Engine A in SwiftUI: the controller, with its safe areas and the keyboard its own.
struct EngineATranscript: UIViewControllerRepresentable {
    let context: ChatEngineContext
    var isEmpty: Bool

    static func make(_ context: ChatEngineContext) -> AnyView {
        AnyView(EngineATranscriptView(context: context))
    }

    func makeUIViewController(context: Context) -> EngineAController {
        let controller = EngineAController(context: self.context)
        controller.isEmpty = isEmpty
        return controller
    }

    func updateUIViewController(_ controller: EngineAController, context: Context) {
        let surface = self.context.surface
        _ = (surface.stackHeight, surface.stackMaxY, surface.composerFocused, surface.showJump)
        controller.isEmpty = isEmpty
        controller.update(self.context)
        self.context.configureRows(controller.list.context)
        controller.applyDisplay(ChatDisplayPreferences.shared.settings(for: self.context.store.summary))
        controller.applyChatLook(CmuxMobileChatLook.current)
    }
}

/// Reads whether the chat has turns (the empty state) so the representable updates when it changes.
private struct EngineATranscriptView: View {
    let context: ChatEngineContext

    var body: some View {
        EngineATranscript(context: context, isEmpty: !context.store.hasTurns)
            .ignoresSafeArea()
    }
}
#endif

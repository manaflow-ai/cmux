#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI
import UIKit

/// Engine D's screen: the transcript document (`EngineDTextView`) under the header, the composer
/// stack docked on the keyboard (`.owned`) or kept clear of the tab's own composer (`.external`),
/// the jump-to-bottom circle above it and the empty state between them.
///
/// Placement follows the current engine (`ChatTranscriptController`): the stack's bottom is pinned
/// to the keyboard layout guide, so UIKit moves it in the keyboard's own animation and with the
/// finger in an interactive dismissal; the transcript's bottom inset is the stack's top, set in the
/// same layout pass, so a reader following the newest row rides the stack frame by frame and a
/// reader scrolled up keeps what they read.
@MainActor
final class EngineDController: UIViewController, UITextViewDelegate, ChatTranscriptScrolling, ChatBenchProbe {
    let placement: ChatDockPlacement
    let surface: AgentChatSurface
    var topInset: CGFloat?
    var onUserScroll: ((CGFloat) -> Void)?
    let textView = EngineDTextView()
    private(set) var document: EngineDDocument!
    private let emptyHost: UIHostingController<AnyView>
    private var dockHost: UIHostingController<AnyView>?
    private var dockContainer: PassthroughView?
    private let jumpHost: UIHostingController<AnyView>
    private let dockGuide = UILayoutGuide()
    private let openArea = UILayoutGuide()
    private var openAreaTop: NSLayoutConstraint?
    private var dockHeightConstraint: NSLayoutConstraint?
    private var externalRestBottom: NSLayoutConstraint?
    private var externalRestBottomMax: NSLayoutConstraint?
    private var keyboardPin: NSLayoutConstraint?
    private var stackHeight: CGFloat = 96
    private var insetStackHeight: CGFloat?
    private var externalRest: CGFloat?
    private var contentHeight: CGFloat = 0
    private var positionedInitially = false
    private var started = false
    private var lastOffsetY: CGFloat = 0
    private var jumpVisibility: JumpToBottomVisibility
    private var shownIdentity: ObjectIdentifier
    private var foldHolding = false
    private var foldHoldCap: Task<Void, Never>?
    private var animator: EngineDScrollAnimator?
    private var settleTask: Task<Void, Never>?
    private var appliedCategory: UIContentSizeCategory?
    private let transcriptTap = UITapGestureRecognizer()

    static let dockGap: CGFloat = 8
    static let contentGap: CGFloat = 8
    static let dockHostHeight: CGFloat = 640
    static let jumpHostSize: CGFloat = 44
    static let findBarClearance: CGFloat = 64

    init(_ context: ChatEngineContext) {
        placement = context.placement
        surface = context.surface
        topInset = context.topInset
        onUserScroll = context.onUserScroll
        emptyHost = UIHostingController(rootView: context.empty)
        if let dock = context.dock {
            dockHost = UIHostingController(rootView: AnyView(
                ProposedWidthLayout { dock }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            ))
        }
        jumpHost = UIHostingController(rootView: context.jump)
        jumpVisibility = JumpToBottomVisibility(isShown: context.surface.showJump)
        shownIdentity = ObjectIdentifier(context.store)
        super.init(nibName: nil, bundle: nil)
        let document = EngineDDocument(store: context.store, surface: context.surface, textView: textView)
        self.document = document
        textView.document = document
        document.context.foldHold = foldHold
        document.didChange = { [weak self] in self?.documentChanged() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A tapped disclosure holds its line while it opens or closes; the change itself is a reload.
    private var foldHold: TranscriptFoldHold {
        TranscriptFoldHold(begin: { [weak self] in self?.holdForDisclosure() },
                           end: { [weak self] in self?.endFoldHold() },
                           swap: { [weak self] in self?.document.reload() },
                           resize: { [weak self] in self?.document.reload() })
    }

    /// The store shown changed (a tab's session was replaced): its rows from the start.
    func update(store: AgentChatStore) {
        let identity = ObjectIdentifier(store)
        if identity != shownIdentity {
            shownIdentity = identity
            endFoldHold(force: true)
            document.show(store: store)
            document.context.foldHold = foldHold
            positionedInitially = false
            surface.following = true
        }
        jumpHost.view.isUserInteractionEnabled = surface.showJump
        if placement == .external { externalMetricsChanged() }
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

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .cmuxMobileBackground
        textView.topEdgeEffect.style = .soft
        textView.delegate = self
        textView.accessibilityIdentifier = "chat.transcript"
        textView.visibleTop = { [weak self] in
            guard let self else { return 0 }
            return self.textView.contentOffset.y + self.headerBottom
        }
        textView.holdsAnchor = { [weak self] in
            guard let self else { return false }
            return self.positionedInitially && (!self.surface.following || self.foldHolding) && self.animator == nil
        }
        textView.didLayout = { [weak self] in self?.transcriptLaidOut() }
        textView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (_: EngineDTextView, _: UITraitCollection) in
            self?.environmentChanged()
        }
        transcriptTap.addTarget(self, action: #selector(transcriptTapped(_:)))
        transcriptTap.cancelsTouchesInView = false
        transcriptTap.delegate = EngineDTapDelegate.shared
        textView.addGestureRecognizer(transcriptTap)
        view.addSubview(textView)
        setContentScrollView(textView, for: .top)

        for host in [emptyHost, jumpHost] + [dockHost].compactMap({ $0 }) {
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
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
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

        // Above a docked keyboard: the guide's top is the view's bottom when it is down.
        let pin = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Self.dockGap)
        pin.isActive = true
        keyboardPin = pin

        switch placement {
        case .owned:
            if let hosted = dockHost?.view {
                // A tall, transparent host whose bottom rides the keyboard; touches above the
                // stack fall through to the transcript.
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
                pan.delegate = EngineDTapDelegate.shared
                dock.addGestureRecognizer(pan)
            }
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

        view.addSubview(jumpHost.view)
        jumpHost.view.isUserInteractionEnabled = surface.showJump
        NSLayoutConstraint.activate([
            jumpHost.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            jumpHost.view.bottomAnchor.constraint(equalTo: dockGuide.topAnchor, constant: -8),
            jumpHost.view.widthAnchor.constraint(equalToConstant: Self.jumpHostSize),
            jumpHost.view.heightAnchor.constraint(equalToConstant: Self.jumpHostSize),
        ])
        for host in [emptyHost, jumpHost] + [dockHost].compactMap({ $0 }) { host.didMove(toParent: self) }

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        surface.scroller = self
        surface.stackHeightFrame = { [weak self] in self?.stackHeightFrame($0) }
        if let height = surface.drawnStackHeight { stackHeightFrame(height) }
        if placement == .external { externalMetricsChanged() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ChatBench.attach(self)
        surface.scroller = self
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ChatBench.detach(self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        environmentChanged()
        if placement == .external, externalRest == nil { externalMetricsChanged() }
        let top = headerBottom
        if openAreaTop?.constant != top { openAreaTop?.constant = top }
        updateStackCeiling(headerBottom: top)
        let padding = max(0, dockGuide.layoutFrame.height + Self.dockGap)
        if abs(view.keyboardLayoutGuide.keyboardDismissPadding - padding) > 0.5 {
            view.keyboardLayoutGuide.keyboardDismissPadding = padding
        }
        updateInsets()
    }

    /// The column's width and the text size: the document lays its rows out for them (first, it builds).
    private func environmentChanged() {
        let width = textView.bounds.width - EngineDTextView.margin * 2
        guard width > 0 else { return }
        document.setEnvironment(width: width, category: textView.traitCollection.preferredContentSizeCategory)
        if !started {
            started = true
            document.start()
        }
    }

    /// Text and Width (per chat): the text size, as a trait override on the transcript only.
    func applyDisplay(_ display: ChatDisplaySettings) {
        let category = display.category(system: traitCollection.preferredContentSizeCategory)
        guard category != appliedCategory else { return }
        appliedCategory = category
        if let category {
            textView.traitOverrides.preferredContentSizeCategory = category
        } else if textView.traitOverrides.contains(UITraitPreferredContentSizeCategory.self) {
            textView.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
        }
    }

    /// The Mac's chat look: the transcript is clear over the chat's backdrop, in the look's style.
    func applyChatLook(_ look: CmuxMobileChatLook?) {
        let background: UIColor = look == nil ? .cmuxMobileBackground : .clear
        if textView.backgroundColor != background { textView.backgroundColor = background }
        let style = look?.interfaceStyle ?? .unspecified
        if overrideUserInterfaceStyle != style { overrideUserInterfaceStyle = style }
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

    private func updateStackCeiling(headerBottom: CGFloat) {
        guard view.window != nil else { return }
        var top = headerBottom + Self.contentGap
        if let dock = dockContainer { top = max(top, dock.frame.minY) }
        let ceiling = view.convert(CGPoint(x: 0, y: top), to: nil).y
        if surface.stackCeiling.map({ abs($0 - ceiling) > 0.5 }) ?? true { surface.stackCeiling = ceiling }
    }

    private var bottomInset: CGFloat {
        max(0, view.bounds.maxY - (dockGuide.layoutFrame.maxY - stackHeight)) + Self.contentGap
    }

    private var bottomOffset: CGPoint {
        let inset = textView.contentInset
        return CGPoint(x: 0, y: max(-inset.top, contentHeight + inset.bottom - view.bounds.height))
    }

    private var distanceFromBottom: CGFloat { bottomOffset.y - textView.contentOffset.y }

    private var scrolledDistanceFromBottom: CGFloat {
        JumpToBottomVisibility.distance(offsetY: textView.contentOffset.y, minOffsetY: -textView.contentInset.top, maxOffsetY: bottomOffset.y)
    }

    private var keyboardDragging: Bool {
        guard textView.isTracking else { return false }
        let keyboardTop = view.keyboardLayoutGuide.layoutFrame.minY
        guard keyboardTop < view.bounds.maxY - 1 else { return false }
        return textView.panGestureRecognizer.location(in: view).y >= dockGuide.layoutFrame.minY
    }

    /// Insets from the header and the stack (short content sits on the stack), and the offset: a
    /// reader following the newest row stays on it; a reader scrolled up keeps the bottom of what
    /// they see on the stack when the keyboard moves it, and nothing moves when the stack grows.
    private func updateInsets() {
        guard view.bounds.height > 0 else { return }
        let bottom = bottomInset
        let headerBottom = self.headerBottom
        let visible = view.bounds.height - headerBottom - bottom
        let top = max(headerBottom, headerBottom + visible - contentHeight)
        let old = textView.contentInset
        let stackGrowth = insetStackHeight.map { stackHeight - $0 } ?? 0
        let bottomDelta = positionedInitially ? bottom - old.bottom - stackGrowth : 0
        insetStackHeight = stackHeight
        if old.top != top || old.bottom != bottom {
            if !textView.isTracking, !textView.isDecelerating, positionedInitially, abs(distanceFromBottom) < 2,
               surface.find?.currentMatch == nil, !foldHolding {
                surface.following = true
            }
            textView.contentInset = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
            textView.verticalScrollIndicatorInsets = UIEdgeInsets(top: headerBottom, left: 0, bottom: bottom, right: 0)
        }
        guard !textView.isTracking, animator == nil else { return }
        if !positionedInitially, contentHeight > 0 || isEmpty {
            positionedInitially = true
            textView.contentOffset = bottomOffset
        } else if positionedInitially, surface.following, !foldHolding {
            if textView.contentOffset != bottomOffset { textView.contentOffset = bottomOffset }
        } else if positionedInitially, bottomDelta != 0 {
            var offset = textView.contentOffset
            offset.y = min(max(-top, offset.y + bottomDelta), bottomOffset.y)
            if offset != textView.contentOffset { textView.contentOffset = offset }
        }
        lastOffsetY = textView.contentOffset.y
        updateJump()
    }

    /// After every layout pass of the document: its height may have changed (a streamed line, a card
    /// laid out at its real height), so the content is placed against the stack again.
    private func transcriptLaidOut() {
        let height = textView.contentSize.height
        guard abs(height - contentHeight) > 0.25 else { return }
        contentHeight = height
        UIView.performWithoutAnimation { updateInsets() }
    }

    private func documentChanged() {
        transcriptLaidOut()
        updateJump()
        scheduleSettle()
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

    /// The external stack's height and resting bottom from the surface (as the current engine).
    func externalMetricsChanged() {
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

    // MARK: Settling TextKit's estimates

    /// While the reader rests, the document above the viewport is laid out a few rows at a time,
    /// so its height is its rows' own before anyone scrolls there (no estimate left to correct).
    private func scheduleSettle() {
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self else { return }
            self.settleTask = nil
            self.settleStep()
        }
    }

    private func settleStep() {
        guard !textView.isTracking, !textView.isDecelerating, animator == nil else {
            scheduleSettle()
            return
        }
        let began = document.meter.begin()
        textView.preserveAnchor()
        let more = document.layOutAbove(limit: 24)
        textView.setNeedsLayout()
        textView.layoutIfNeeded()
        document.meter.end("settle", began)
        guard more else { return }
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(32))
            guard let self else { return }
            self.settleTask = nil
            self.settleStep()
        }
    }

    // MARK: Disclosures

    private func holdForDisclosure() {
        guard isViewLoaded, positionedInitially, !textView.isTracking else { return }
        foldHolding = true
        surface.following = false
        foldHoldCap?.cancel()
        foldHoldCap = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.endFoldHold()
        }
    }

    private func endFoldHold(force: Bool = false) {
        guard foldHolding else { return }
        foldHolding = false
        foldHoldCap?.cancel()
        foldHoldCap = nil
        guard !force, !textView.isTracking, !textView.isDecelerating, surface.find?.currentMatch == nil else { return }
        if abs(distanceFromBottom) < 2 { surface.following = true }
    }

    // MARK: Keyboard

    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        view.setNeedsLayout()
        let remaining = UIView.inheritedAnimationDuration
        guard remaining > 0 else { return view.layoutIfNeeded() }
        UIView.animate(withDuration: remaining, delay: 0, options: [.beginFromCurrentState]) { self.view.layoutIfNeeded() }
    }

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
        endFoldHold(force: true)
        animator?.stop()
        animator = nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y
        if scrollView.isTracking { onUserScroll?(lastOffsetY - y) }
        lastOffsetY = y
        updateJump()
        document.readAheadIfNear()
        guard animator == nil else { return }
        let away = scrolledDistanceFromBottom > 80
        if foldHolding, !scrollView.isTracking { return }
        if scrollView.isTracking || scrollView.isDecelerating {
            surface.following = !away
        } else if !away, surface.find?.currentMatch == nil {
            surface.following = true
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { restingAgain() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { restingAgain() }

    private func restingAgain() {
        document.spillIfResting()
        scheduleSettle()
    }

    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
        guard case .link(let url) = textItem.content else { return defaultAction }
        let context = document.context
        return UIAction { _ in context.open(url) }
    }

    private func updateJump() {
        let shown: Bool
        if isEmpty {
            jumpVisibility = JumpToBottomVisibility()
            shown = false
        } else {
            shown = jumpVisibility.update(offsetY: textView.contentOffset.y, minOffsetY: -textView.contentInset.top,
                                          maxOffsetY: bottomOffset.y, keyboardDragging: keyboardDragging)
        }
        guard surface.showJump != shown else { return }
        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.showJump = shown }
        jumpHost.view.isUserInteractionEnabled = shown
    }

    // MARK: ChatTranscriptScrolling

    func scrollTranscript(toTop: Bool, animated: Bool) {
        textView.haltScrollMomentum()
        endFoldHold(force: true)
        surface.following = !toTop
        view.layoutIfNeeded()
        if toTop {
            scroll(to: { [weak self] in -(self?.textView.contentInset.top ?? 0) }, animated: animated)
        } else {
            scroll(to: { [weak self] in self?.bottomOffset.y ?? 0 }, animated: animated)
        }
    }

    func scrollTranscript(toContentY y: CGFloat, animated: Bool) {
        textView.haltScrollMomentum()
        endFoldHold(force: true)
        surface.following = false
        view.layoutIfNeeded()
        let wanted = y - headerBottom - Self.findBarClearance
        scroll(to: { [weak self] in
            guard let self else { return wanted }
            return min(max(-self.textView.contentInset.top, wanted), max(-self.textView.contentInset.top, self.bottomOffset.y))
        }, animated: animated)
    }

    func revealFindBlock(_ findBlock: String, position: Double, animated: Bool) {
        textView.haltScrollMomentum()
        let id = ChatTranscriptList.rowID(findBlock: findBlock)
        guard let frame = document.frame(of: id) else { return }
        scrollTranscript(toContentY: frame.minY + max(0, frame.height * CGFloat(position) - 24), animated: animated)
    }

    func readingTurn(among turnIDs: [String]) -> (index: Int, aboveTop: Bool)? {
        let visibleTop = textView.contentOffset.y + headerBottom + Self.findBarClearance
        var found: (Int, Bool)?
        for (index, id) in turnIDs.enumerated() {
            guard let top = document.top(of: document.promptRowID(turn: id)) else { continue }
            if top <= visibleTop + 1 { found = (index, top < visibleTop - 1) } else { break }
        }
        return found
    }

    /// Reduce Motion: a jump lands at once.
    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    /// A jump: a long one cuts to one screen short of the target first; the rest glides on a
    /// critically damped spring, one display frame at a time, so TextKit lays out every frame it
    /// shows (an animated content offset jumps the model to the end and draws the frames between
    /// from fragments never laid out). The target is read every frame: the document settles as
    /// it lays out.
    private func scroll(to target: @escaping @MainActor () -> CGFloat, animated: Bool) {
        textView.haltScrollMomentum()
        animator?.stop()
        animator = nil
        guard animated, !reducesMotion() else {
            textView.contentOffset.y = target()
            textView.layoutIfNeeded()
            textView.contentOffset.y = target()
            updateJump()
            return
        }
        let screen = textView.bounds.height
        let distance = target() - textView.contentOffset.y
        if abs(distance) > screen * 1.5 {
            textView.contentOffset.y = target() - (distance > 0 ? screen : -screen)
            textView.layoutIfNeeded()
        }
        let animator = EngineDScrollAnimator(scrollView: textView, target: target) { [weak self] in
            guard let self else { return }
            self.animator = nil
            self.updateJump()
            self.restingAgain()
        }
        self.animator = animator
        animator.start()
    }

    // MARK: ChatBenchProbe

    var benchScrollView: UIScrollView? { textView }

    /// Engine D's main-thread sections (`EngineDMeter`) and the anchor meter: how often and how
    /// far TextKit's estimates moved the reader's row before it was put back.
    var benchCounters: [String: Double] {
        var out = document.meter.values
        out["anchorCorrections"] = Double(textView.anchorCorrections)
        out["anchorCorrectionPt"] = Double(textView.anchorCorrectionDistance)
        out["rowsReplaced"] = Double(document.rowsReplaced)
        out["reloads"] = Double(document.reloads)
        return out
    }

    func benchVisibleRows(in window: UIWindow) -> [ChatBenchRow] {
        document.laidOutRows(in: textView.bounds).map { row in
            ChatBenchRow(id: row.id, frame: Self.drawn(row.frame, in: textView, window: window))
        }
    }

    /// A rect in the view's bounds as drawn this frame in the window (presentation layers).
    private static func drawn(_ rect: CGRect, in view: UIView, window: UIWindow) -> CGRect {
        var layer: CALayer = view.layer
        var out = rect
        while let superlayer = layer.superlayer {
            let presented = layer.presentation() ?? layer
            out = presented.convert(out, to: superlayer.presentation() ?? superlayer)
            if superlayer === window.layer { break }
            layer = superlayer
        }
        return out
    }

    #if DEBUG
    /// The anchor meter: how often and how far TextKit's estimates moved the reader's row (corrected).
    var anchorCorrections: (count: Int, distance: CGFloat) { (textView.anchorCorrections, textView.anchorCorrectionDistance) }
    #endif
}

/// A content offset glide driven by the display link: `spring(duration: 0.4, bounce: 0)`.
@MainActor
final class EngineDScrollAnimator {
    private weak var scrollView: UIScrollView?
    private let target: @MainActor () -> CGFloat
    private let completion: @MainActor () -> Void
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var from: CGFloat = 0
    static let duration: CFTimeInterval = 0.4

    init(scrollView: UIScrollView, target: @escaping @MainActor () -> CGFloat, completion: @escaping @MainActor () -> Void) {
        self.scrollView = scrollView
        self.target = target
        self.completion = completion
    }

    func start() {
        guard let scrollView else { return }
        from = scrollView.contentOffset.y
        startTime = CACurrentMediaTime()
        let link = CADisplayLink(target: EngineDLinkTarget { [weak self] link in self?.tick(link) }, selector: #selector(EngineDLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    private func tick(_ link: CADisplayLink) {
        guard let scrollView else { return stop() }
        let t = link.targetTimestamp - startTime
        // A critically damped spring that settles in `duration` (SwiftUI's bounce 0).
        let omega = 2 * Double.pi / Self.duration
        let progress = t >= Self.duration ? 1 : 1 - (1 + omega * t) * exp(-omega * t)
        let to = target()
        scrollView.contentOffset.y = from + (to - from) * CGFloat(progress)
        if t >= Self.duration {
            scrollView.contentOffset.y = target()
            stop()
            completion()
        }
    }
}

/// Breaks a display link's retain of its owner.
@MainActor
final class EngineDLinkTarget: NSObject {
    private let action: @MainActor (CADisplayLink) -> Void
    init(_ action: @escaping @MainActor (CADisplayLink) -> Void) { self.action = action }
    @objc func tick(_ link: CADisplayLink) { action(link) }
}

/// The transcript's end-editing tap and the composer's swipe run beside the views' own gestures,
/// and the tap never takes a touch on a text field in a card.
final class EngineDTapDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor static let shared = EngineDTapDelegate()
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard g is UITapGestureRecognizer else { return true }
        var view = touch.view
        while let current = view {
            if current is EngineDTextView { return true }
            if current is UITextInput { return false }
            view = current.superview
        }
        return true
    }
}
#endif

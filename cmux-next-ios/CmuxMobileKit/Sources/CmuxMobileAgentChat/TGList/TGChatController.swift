#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSupport
import SwiftUI
import UIKit

/// The agent chat on a `TGListView`: what Telegram's `ChatControllerNode` does for its history
/// list. It lays out the list under the header, docks the composer stack to the keyboard, and
/// gives the list its insets in the same layout pass the keyboard or the stack moves in, so the
/// rows and the composer move as one. The rows, the composer stack, the jump button and the empty
/// state are the chat's own views; only the list and this layout are new.
@MainActor
final class TGChatController: UIViewController, ChatTranscriptScrolling, UIGestureRecognizerDelegate {
    let placement: ChatDockPlacement
    let surface: AgentChatSurface
    var topInset: CGFloat? { didSet { if oldValue != topInset, isViewLoaded { view.setNeedsLayout() } } }
    var onUserScroll: ((CGFloat) -> Void)?
    var isEmpty = false {
        didSet {
            guard oldValue != isEmpty, isViewLoaded else { return }
            view.setNeedsLayout()
            updateJump()
        }
    }

    private let history: TGChatHistory
    private var list: TGListView { history.list }
    /// Its rows list no elements while the chat is out of sight (`TGChatHistory.outOfSight`).
    var outOfSight: Bool {
        get { history.outOfSight }
        set { history.outOfSight = newValue }
    }
    private let emptyHost: UIHostingController<AnyView>
    private var dockHost: UIHostingController<AnyView>?
    private var dockContainer: PassthroughView?
    /// A pull down on the composer stack takes the keyboard with the finger (`MobileComposerPull`).
    private var composerPull: MobileComposerPull?
    private var jumpHost: UIHostingController<AnyView>?
    private let dockGuide = UILayoutGuide()
    private let openArea = UILayoutGuide()
    private var openAreaTop: NSLayoutConstraint?
    private var dockHeightConstraint: NSLayoutConstraint?
    private var externalRestBottom: NSLayoutConstraint?
    private var externalRestBottomMax: NSLayoutConstraint?
    private var keyboardPin: NSLayoutConstraint?
    private var stackHeight: CGFloat = 96
    private var externalRest: CGFloat?
    private var keyboardUp = false
    private var keyboardSettlesAt: CFTimeInterval = 0
    private var shownIdentity: ObjectIdentifier?
    private var jumpVisibility: JumpToBottomVisibility
    private let topFade = TGEdgeFade(edge: .top)
    private let bottomFade = TGEdgeFade(edge: .bottom)
    private let transcriptTap = UITapGestureRecognizer()
    private var appliedDisplay: ChatDisplaySettings?
    private var appliedCategory: UIContentSizeCategory?
    private var meter: TGChatMeter?

    static let dockGap: CGFloat = 8
    static let contentGap: CGFloat = 8
    static let dockHostHeight: CGFloat = 640
    static let jumpHostSize: CGFloat = 44
    static let findBarClearance: CGFloat = 64

    init(placement: ChatDockPlacement, surface: AgentChatSurface, store: AgentChatStore, empty: AnyView, dock: AnyView?, jump: AnyView?) {
        self.placement = placement
        self.surface = surface
        history = TGChatHistory(store: store, surface: surface)
        emptyHost = UIHostingController(rootView: empty)
        if dock != nil { dockHost = UIHostingController(rootView: AnyView(EmptyView())) }
        if let jump { jumpHost = UIHostingController(rootView: jump) }
        jumpVisibility = JumpToBottomVisibility(isShown: surface.showJump)
        shownIdentity = ObjectIdentifier(store)
        super.init(nibName: nil, bundle: nil)
        history.context.foldHold = TranscriptFoldHold(
            begin: {},
            end: {},
            swap: { [weak self] in self?.history.showSettlingRows() },
            resize: { [weak self] in self?.history.resizeForFold() }
        )
        history.onChange = { [weak self] in self?.rowsChanged() }
        history.insets = { [weak self] in self?.listInsets }
        if let dock { dockHost?.rootView = Self.measuring(dock) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Hosted SwiftUI at its ideal height for the proposed width, bottom aligned.
    private static func measuring(_ view: AnyView) -> AnyView {
        AnyView(
            ProposedWidthLayout { view }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        )
    }

    var rowContext: ChatRowContext { history.context }

    func update(store: AgentChatStore, empty: AnyView, dock: AnyView?, jump: AnyView?) {
        let identity = ObjectIdentifier(store)
        if let shown = shownIdentity, shown != identity {
            history.show(store: store)
            emptyHost.rootView = empty
            if let dock { dockHost?.rootView = Self.measuring(dock) }
            if let jump { jumpHost?.rootView = jump }
            surface.following = true
        }
        shownIdentity = identity
        jumpHost?.view.isUserInteractionEnabled = surface.showJump
        if placement == .external { externalMetricsChanged() }
    }

    func applyChatLook(_ look: CmuxMobileChatLook?) {
        loadViewIfNeeded()
        let background: UIColor = look == nil ? .cmuxMobileBackground : .clear
        if list.backgroundColor != background { list.backgroundColor = background }
        let style = look?.interfaceStyle ?? .unspecified
        if overrideUserInterfaceStyle != style { overrideUserInterfaceStyle = style }
        topFade.ground = look?.groundColor
        bottomFade.ground = look?.groundColor
    }

    /// Text and Width (per chat): the text size the rows draw at, and their column.
    func applyDisplay(_ display: ChatDisplaySettings) {
        let category = display.category(system: traitCollection.preferredContentSizeCategory)
        appliedDisplay = display
        if category != appliedCategory {
            appliedCategory = category
            if let category {
                list.traitOverrides.preferredContentSizeCategory = category
            } else if list.traitOverrides.contains(UITraitPreferredContentSizeCategory.self) {
                list.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            }
        }
        history.columnCap = display.fullWidth ? nil : ChatDisplaySettings.standardColumn
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.keyboardLayoutGuide.followsUndockedKeyboard = false
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        view.addLayoutGuide(dockGuide)
        view.addLayoutGuide(openArea)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: TGChatController, _: UITraitCollection) in
            if let display = controller.appliedDisplay { controller.applyDisplay(display) }
        }

        list.frame = view.bounds
        list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        list.backgroundColor = .cmuxMobileBackground
        list.clipsToBounds = true
        view.addSubview(list)
        list.onScroll = { [weak self] travel in self?.listScrolled(fingerTravel: travel) }
        list.onEndScrolling = { [weak self] in self?.history.spillIfResting() }
        // A tap on the transcript while the composer is focused lowers the keyboard.
        transcriptTap.addTarget(self, action: #selector(transcriptTapped(_:)))
        transcriptTap.cancelsTouchesInView = false
        transcriptTap.delegate = self
        list.addGestureRecognizer(transcriptTap)

        for fade in [topFade, bottomFade] {
            fade.isUserInteractionEnabled = false
            fade.isAccessibilityElement = false
            view.addSubview(fade)
        }
        topFade.isHidden = placement != .external
        bottomFade.alpha = 0
        bottomFade.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bottomFade.topAnchor.constraint(equalTo: dockGuide.topAnchor),
            bottomFade.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomFade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomFade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        for host in [emptyHost] + [dockHost, jumpHost].compactMap({ $0 }) {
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

        // The stack's bottom rides the keyboard: UIKit moves it in the keyboard's own animation
        // and with the finger during an interactive dismissal.
        let pin = dockGuide.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Self.dockGap)
        pin.isActive = true
        keyboardPin = pin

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
            // A pull down on the composer takes the keyboard with the finger: UIKit's own interactive
            // dismissal (`MobileComposerPull`), not an end-editing once the pan passed 14 pt.
            let pull = MobileComposerPull(bar: dock, paddingView: view)
            pull.pan.addTarget(self, action: #selector(composerPulled(_:)))
            composerPull = pull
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
        #if DEBUG
        meter = TGChatMeter(controller: self)
        #endif
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        meter?.start()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        meter?.stop()
    }

    private var keyboardPinApplies: Bool {
        let frame = view.keyboardLayoutGuide.layoutFrame
        return frame.width >= view.bounds.width - 1 && frame.maxY >= view.bounds.maxY - 1
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let pin = keyboardPin, pin.isActive != keyboardPinApplies {
            pin.isActive = keyboardPinApplies
            view.setNeedsLayout()
            view.layoutIfNeeded()
            return
        }
        if placement == .external, externalRest == nil { externalMetricsChanged() }
        let top = headerBottom
        if openAreaTop?.constant != top { openAreaTop?.constant = top }
        emptyHost.view.isHidden = !isEmpty
        updateStackRoom(headerBottom: top)
        if placement == .external {
            let chrome = CGRect(x: 0, y: 0, width: view.bounds.width, height: top)
            if topFade.frame != chrome { topFade.frame = chrome }
        }
        // A pull on the stack holds its own padding until the finger lets go (`MobileComposerPull`).
        let padding = max(0, dockGuide.layoutFrame.height + Self.dockGap)
        if composerPull?.isPulling != true, abs(view.keyboardLayoutGuide.keyboardDismissPadding - padding) > 0.5 {
            view.keyboardLayoutGuide.keyboardDismissPadding = padding
        }
        updateInsets()
    }

    // MARK: Insets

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

    private func updateStackRoom(headerBottom: CGFloat) {
        guard view.window != nil else { return }
        var top = headerBottom + Self.contentGap
        if let dock = dockContainer { top = max(top, dock.frame.minY) }
        let room = max(0, dockGuide.layoutFrame.maxY - top)
        if surface.stackRoom.map({ abs($0 - room) > 0.5 }) ?? true { surface.stackRoom = room }
    }

    /// From the stack's top edge to the page's bottom, plus the gap over the stack.
    private var bottomInset: CGFloat {
        max(0, view.bounds.maxY - (dockGuide.layoutFrame.maxY - stackHeight)) + Self.contentGap
    }

    /// The list's insets from the header and the stack, in the layout pass that moved them: inside
    /// the keyboard's animation the rows take its curve, and a frame of the stack's own growth
    /// moves them at once.
    private var listInsets: (near: CGFloat, far: CGFloat)? {
        guard isViewLoaded, view.bounds.height > 0 else { return nil }
        return (bottomInset + history.trailingGap, headerBottom + Self.contentGap)
    }

    private func updateInsets() {
        guard let (near, far) = listInsets else { return }
        let animation: TGListAnimation? = UIView.inheritedAnimationDuration > 0 && UIView.areAnimationsEnabled ? .inherited : nil
        list.setInsets(near: near, far: far, animation: animation)
        updateJump()
    }

    private func stackHeightFrame(_ height: CGFloat) {
        guard abs(stackHeight - height) > 0.01 else { return }
        stackHeight = height
        dockContainer?.interactiveHeight = height
        dockHeightConstraint?.constant = height
        view.setNeedsLayout()
        UIView.performWithoutAnimation { updateInsets() }
        if placement == .external, let target = surface.stackHeight, abs(target - height) < 0.5 { externalMetricsChanged() }
    }

    // MARK: The external stack (a workspace tab's composer)

    private var externalStackRests: Bool {
        guard !surface.composerFocused, !keyboardUp, CACurrentMediaTime() >= keyboardSettlesAt else { return false }
        if view.keyboardLayoutGuide.layoutFrame.minY < view.bounds.maxY - 1 { return false }
        if let drawn = surface.drawnStackHeight, let height = surface.stackHeight, abs(drawn - height) >= 0.5 { return false }
        return true
    }

    private var isDrawnAtOwnSize: Bool {
        guard let window = view.window, view.bounds.width > 0, view.bounds.height > 0 else { return false }
        let drawn = view.convert(view.bounds, to: window)
        return abs(drawn.width - view.bounds.width) < 0.5 && abs(drawn.height - view.bounds.height) < 0.5
    }

    /// The external stack's height and resting bottom from the surface (TabsKit draws it; it
    /// reports its bottom in screen space, and that is its resting place only while the keyboard
    /// is down and the page is drawn at its own size).
    private func externalMetricsChanged() {
        guard placement == .external, isViewLoaded else { return }
        if let maxY = surface.stackMaxY, isDrawnAtOwnSize, externalStackRests {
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
        // UIKit posts this inside the keyboard's animation: laying out now moves the stack and
        // the rows on the keyboard's own curve, as one.
        let top = notifiedTop(note)
        view.setNeedsLayout()
        let remaining = UIView.inheritedAnimationDuration
        let noted = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0
        keyboardUp = top < view.bounds.maxY - 1
        if placement == .external {
            let duration = max(remaining, noted)
            keyboardSettlesAt = max(keyboardSettlesAt, CACurrentMediaTime() + duration + 0.05)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(duration + 0.06))
                self?.externalMetricsChanged()
            }
        }
        // A let-go UIKit finishes in a few frames gets a short ease instead of a cut (`MobileKeyboardRelease`).
        MobileKeyboardRelease.ride { self.view.layoutIfNeeded() }
    }

    private func notifiedTop(_ note: Notification) -> CGFloat {
        guard let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
              let window = view.window else { return view.bounds.maxY }
        let frame = view.convert(end, from: window.screen.coordinateSpace)
        guard frame.height > 0, frame.width >= view.bounds.width - 1, frame.maxY >= view.bounds.maxY - 1 else { return view.bounds.maxY }
        return min(view.bounds.maxY, frame.minY)
    }

    @objc private func transcriptTapped(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, surface.composerFocused else { return }
        surface.composerFocused = false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === transcriptTap else { return true }
        var view = touch.view
        while let current = view {
            if current is UITextInput { return false }
            view = current.superview
        }
        return true
    }

    // MARK: Following and the jump button

    /// How far the reader is from the newest row (large when it is nowhere near).
    private var distanceFromNewest: CGFloat { max(0, list.distanceFromNewest ?? 100_000) }

    private func listScrolled(fingerTravel: CGFloat?) {
        if let fingerTravel { onUserScroll?(fingerTravel) }
        surface.following = distanceFromNewest <= list.followSlack
        updateJump()
    }

    private func rowsChanged() {
        if !list.isMoving { surface.following = distanceFromNewest <= list.followSlack }
        updateJump()
    }

    /// Each step of a pull on the composer: the jump button reads `keyboardDragging` again.
    @objc private func composerPulled(_ pan: UIPanGestureRecognizer) {
        updateJump()
    }

    private var keyboardDragging: Bool {
        if let pull = composerPull, pull.isPulling {
            return view.keyboardLayoutGuide.layoutFrame.minY < view.bounds.maxY - 1
        }
        guard list.isTracking else { return false }
        guard view.keyboardLayoutGuide.layoutFrame.minY < view.bounds.maxY - 1 else { return false }
        return list.panGestureRecognizer.location(in: view).y >= dockGuide.layoutFrame.minY
    }

    private func updateJump() {
        let shown: Bool
        if isEmpty || history.isEmpty {
            jumpVisibility = JumpToBottomVisibility()
            shown = false
        } else {
            shown = jumpVisibility.update(offsetY: -distanceFromNewest, minOffsetY: -1_000_000, maxOffsetY: 0, keyboardDragging: keyboardDragging)
        }
        let under: CGFloat = !isEmpty && distanceFromNewest > 1 ? 1 : 0
        if bottomFade.alpha != under { bottomFade.alpha = under }
        guard surface.showJump != shown else { return }
        // SwiftUI observes `showJump`, and this pass can run inside SwiftUI's graph update (the
        // stack's drawn-height report, `updateUIViewController`): the animated write waits for the
        // update to end and is worked out again then (`ChatGraphUpdate`). Written here it aborted
        // the app.
        guard !ChatGraphUpdate.isRunning else {
            ChatGraphUpdate.afterUpdate { [weak self] in self?.updateJump() }
            return
        }
        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.showJump = shown }
        jumpHost?.view.isUserInteractionEnabled = shown
    }

    // MARK: ChatTranscriptScrolling

    func scrollTranscript(toTop: Bool, animated: Bool) {
        let animated = animated && !UIAccessibility.isReduceMotionEnabled && view.window != nil
        if toTop {
            surface.following = false
            history.scrollToOldest(animated: animated)
        } else {
            surface.following = true
            history.scrollToNewest(animated: animated)
        }
        updateJump()
    }

    /// The list has no content offset to scroll to: Find in Chat and the turn bar name a row
    /// (`revealFindBlock`).
    func scrollTranscript(toContentY y: CGFloat, animated: Bool) {}

    func revealFindBlock(_ findBlock: String, position: Double, animated: Bool) {
        surface.following = false
        history.reveal(ChatTranscriptList.rowID(findBlock: findBlock), position: position, clearance: Self.findBarClearance,
                       animated: animated && !UIAccessibility.isReduceMotionEnabled)
        updateJump()
    }

    func readingTurn(among turnIDs: [String]) -> (index: Int, aboveTop: Bool)? {
        let visibleTop = headerBottom + Self.findBarClearance
        let rows = list.loadedRows()
        guard let reading = rows.first(where: { $0.frame.maxY > visibleTop + 1 }) ?? rows.last,
              let turn = history.row(reading.id)?.turnID, let index = turnIDs.firstIndex(of: turn) else { return nil }
        let prompt = list.frame(of: "u-\(turn)")
        return (index, prompt.map { $0.minY < visibleTop - 1 } ?? true)
    }

    // MARK: Numbers for the perf dashboard

    fileprivate var counters: [String: Double] {
        [
            "chat.rows": Double(history.rowCount),
            "chat.views": Double(list.nodeCount),
            "chat.viewsMade": Double(list.nodesMade),
            "chat.applies": Double(list.applies),
            "chat.applyMaxMs": list.maxApplySeconds * 1000,
            "chat.reloadMaxMs": history.maxReloadSeconds * 1000,
            "chat.layoutsMain": Double(history.layoutsOnMain),
            "chat.layoutsOffMain": Double(history.layoutsOffMain),
            "chat.hostedMeasures": Double(history.hostedMeasures),
            "chat.turns": Double(history.store.turns.count),
        ]
    }
}

/// Posts the list's counters once a second for the perf dashboard's sampler (named gauges by
/// notification, so this file needs nothing from the sampler).
@MainActor
private final class TGChatMeter {
    private weak var controller: TGChatController?
    private var task: Task<Void, Never>?

    init(controller: TGChatController) { self.controller = controller }

    func start() {
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let controller = self?.controller else { return }
                for (name, value) in controller.counters {
                    NotificationCenter.default.post(name: Notification.Name("cmux.perf.gauge"), object: nil,
                                                    userInfo: ["name": name, "value": value])
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

/// Solid over the page's edge, clear toward the rows: the header's side for a workspace tab, and
/// the strip under the composer stack.
@MainActor
private final class TGEdgeFade: UIView {
    private static let tail: CGFloat = 18
    private let edge: UIRectEdge

    override class var layerClass: AnyClass { CAGradientLayer.self }
    private var gradient: CAGradientLayer { layer as! CAGradientLayer }

    init(edge: UIRectEdge) {
        self.edge = edge
        super.init(frame: .zero)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TGEdgeFade, _: UITraitCollection) in view.updateColors() }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = max(bounds.height, 1)
        let turn = edge == .bottom ? min(bounds.height, Self.tail) / height : max(0, bounds.height - Self.tail) / height
        gradient.locations = [0, NSNumber(value: Double(turn)), 1]
    }

    var ground: UIColor? {
        didSet { if ground != oldValue { updateColors() } }
    }

    private func updateColors() {
        let color = (ground ?? UIColor(Color.cmuxMobileBackground)).resolvedColor(with: traitCollection)
        let solid = color.cgColor, clear = color.withAlphaComponent(0).cgColor
        gradient.colors = edge == .bottom ? [clear, solid, solid] : [solid, solid, clear]
    }
}

/// SwiftUI wrapper for `TGChatController` (the `chat.telegram` developer switch picks it).
struct TGChatRepresentable: UIViewControllerRepresentable {
    let placement: ChatDockPlacement
    let surface: AgentChatSurface
    var topInset: CGFloat?
    var onUserScroll: ((CGFloat) -> Void)?
    var isEmpty: Bool
    let store: AgentChatStore
    let configureRows: (ChatRowContext) -> Void
    let empty: AnyView
    let dock: AnyView?
    let jump: AnyView?

    func makeUIViewController(context: Context) -> TGChatController {
        let controller = TGChatController(placement: placement, surface: surface, store: store, empty: empty, dock: dock, jump: jump)
        controller.topInset = topInset
        controller.onUserScroll = onUserScroll
        controller.isEmpty = isEmpty
        controller.update(store: store, empty: empty, dock: dock, jump: jump)
        configureRows(controller.rowContext)
        return controller
    }

    func updateUIViewController(_ controller: TGChatController, context: Context) {
        controller.topInset = topInset
        controller.onUserScroll = onUserScroll
        _ = (surface.stackHeight, surface.stackMaxY, surface.composerFocused, surface.showJump)
        // This runs inside SwiftUI's graph update: what the controller tells SwiftUI waits for it
        // to end (`ChatGraphUpdate`).
        ChatGraphUpdate.run {
            controller.isEmpty = isEmpty
            controller.update(store: store, empty: empty, dock: dock, jump: jump)
        }
        configureRows(controller.rowContext)
        controller.applyDisplay(ChatDisplayPreferences.shared.settings(for: store.summary))
        controller.applyChatLook(CmuxMobileChatLook.current)
        // Out of the accessibility tree while not seen (`chatOutOfSight`).
        let outOfSight = context.environment.chatOutOfSight
        if controller.view.accessibilityElementsHidden != outOfSight { controller.view.accessibilityElementsHidden = outOfSight }
        controller.outOfSight = outOfSight
    }
}
#endif

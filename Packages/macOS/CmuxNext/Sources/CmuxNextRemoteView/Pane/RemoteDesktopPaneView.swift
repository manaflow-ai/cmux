public import AppKit
import CmuxNextDesign
import CmuxNextWakeups

// Every build: Release shows it only for a Cloud machine's desktop over its Native link
// (RemoteViewAvailability).
/// The remote desktop pane: video, input surface and chrome variant A.
/// AppKit, manual layout. It renders a `RemotePaneState` and reports the
/// viewer's choices through closures; `RemoteDesktopPane` owns the state.
public final class RemoteDesktopPaneView: NSView {
    private struct LayoutKey: Equatable {
        let bounds: NSRect
        let contentGeneration: UInt64
        let connectingCardID: ObjectIdentifier?
        let handleHidden: Bool
        let bannerHidden: Bool
        let cardHidden: Bool
        let indicatorHidden: Bool
        let handleTopInset: CGFloat
        let toolbarHeight: CGFloat
        let indicatorHeight: CGFloat
    }

    let video = RemoteVideoView()
    let capture = RemoteInputCaptureView()
    let toolbar = RemoteHoverToolbar()
    let banner = RemoteLatencyBanner()
    let card = RemoteStateCard()
    let upstreamIndicator = RemoteUpstreamIndicator()
    /// The handle a faded bar leaves at the top center (``RemoteTopBarRules/handle``): it says the bar is there.
    let handle = RemoteTopBarHandle()
    /// How the bar comes back, Rust's answer for the default reveal (`best`), shared with Screen Sharing's viewer.
    static let topBar = RemoteTopBarRules.of("")
    /// The person chose More › Keep Toolbar Shown: the bar stays up over the live picture (this pane only).
    var keepsToolbarShown = false {
        didSet {
            guard keepsToolbarShown != oldValue else { return }
            toolbar.keepsShown = keepsToolbarShown
            updateToolbarVisibility(animated: true)
        }
    }
    /// The handle or a keyboard release brought the bar back while the pointer is elsewhere: it stays until the idle delay.
    private var revealedUntilIdle = false
    private let revealTimer = DemandTimer(owner: "remote-desktop.toolbar-reveal")
    /// How long a bar brought back without the pointer stays before it fades again.
    static let revealHold = Duration.milliseconds(2500)
    private var colors = RemotePaneColors()
    private var state: RemotePaneState?
    private var settings = RemoteDesktopSettings()
    private var shownOverlay: RemotePaneOverlay?
    /// The machine this pane connects to, as its Connect card named it: the connecting card draws
    /// it in that card's frame. Nil names it by ``RemotePaneState/hostName``.
    public var connectionTarget: RemoteConnectionTarget? {
        didSet {
            guard connectionTarget != oldValue, let state else { return }
            shownOverlay = nil
            render(state: state, settings: settings)
        }
    }
    /// The connecting card: the Connect card's frame, spinner and Cancel (`.connecting`).
    private(set) var connectingCard: RemoteViewUnavailableView?
    private var isHovering = false
    private var tracking: NSTrackingArea?
    /// One cursor: the overlay and the local pointer's shape (cap `cursor`).
    private(set) lazy var cursor = RemoteCursorCoordinator(video: video, capture: capture)
    private var layoutGeneration: UInt64 = 0
    private var lastLayoutKey: LayoutKey?
    var onLayoutFrames: (@MainActor () -> Void)?

    static let toolbarInset: CGFloat = 8

    nonisolated public override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for view in [video, capture, toolbar, handle, banner, upstreamIndicator, card] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        toolbar.alphaValue = 0
        handle.isHidden = true
        handle.onReveal = { [weak self] in self?.revealToolbar() }
        toolbar.showsKeepShown = Self.topBar.pin
        toolbar.leavesStopApart = Self.topBar.leaveApart
        toolbar.onKeepShown = { [weak self] in self?.keepsToolbarShown.toggle() }
        banner.isHidden = true
        card.isHidden = true
        upstreamIndicator.isHidden = true
        capture.geometry = { [weak self] in self?.video.geometry }
        _ = cursor
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// False shows only the video: no toolbar, state card, banner or stock pointer (an embedded preview draws its own).
    public var showsChrome = true {
        didSet {
            guard showsChrome != oldValue else { return }
            guard let state else { return }
            shownOverlay = nil
            render(state: state, settings: settings)
        }
    }

    /// The view that takes keyboard focus for the pane.
    public var focusView: NSView { capture }

    func render(state: RemotePaneState, settings: RemoteDesktopSettings) {
        self.state = state
        self.settings = settings
        capture.controller.settings = settings
        capture.controlMode = state.effectiveMode == .control
        cursor.showsOverlay = showsChrome
        cursor.update()
        toolbar.update(state: state, settings: settings, colors: colors)
        banner.isHidden = !state.showsLatencyBanner || !showsChrome
        if state.showsLatencyBanner { banner.update(state: state, colors: colors) }
        upstreamIndicator.update(kinds: state.upstreamIndicator, colors: colors)
        handle.tint = colors.textSecondary
        if state.overlay != shownOverlay || state.overlay == nil {
            shownOverlay = state.overlay
            showConnectingCard(state.overlay == .connecting && showsChrome ? state : nil)
            card.isHidden = state.overlay == nil || state.overlay == .connecting || !showsChrome
            if let overlay = state.overlay, overlay != .connecting {
                card.configure(overlay: overlay, host: state.hostName, viaCloudTunnel: state.viaCloudTunnel, reconnecting: state.reconnecting,
                               colors: colors)
            }
        }
        setAccessibilityLabel(RemoteViewStrings.accessibilityPane(state.hostName))
        updateToolbarVisibility(animated: true)
        layoutGeneration &+= 1
        needsLayout = true
    }

    /// Shows the connecting card for `state`, or removes it (nil). Made once per connect, so the
    /// transport's later statuses redraw nothing.
    private func showConnectingCard(_ state: RemotePaneState?) {
        guard let state else {
            if connectingCard != nil {
                connectingCard?.removeFromSuperview()
                connectingCard = nil
                layoutGeneration &+= 1
            }
            return
        }
        let target = connectionTarget ?? RemoteConnectionTarget(name: state.hostName, kind: .desktop)
        let content = RemoteViewUnavailableView.Content.connecting(target, reconnecting: state.reconnecting)
        guard connectingCard?.content != content else { return }
        connectingCard?.removeFromSuperview()
        let next = RemoteViewUnavailableView(content: content)
        next.onCancel = { [weak self] in self?.card.onCancel?() }
        next.translatesAutoresizingMaskIntoConstraints = true
        next.frame = bounds
        addSubview(next, positioned: .below, relativeTo: toolbar)
        connectingCard = next
        layoutGeneration &+= 1
    }

    // MARK: Theme

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshColors()
    }

    private func refreshColors() {
        let next = performWithTheme { RemotePaneColors.resolved() }
        guard next != colors else { return }
        colors = next
        video.setBackground(next.background)
        if let state {
            shownOverlay = nil
            render(state: state, settings: settings)
        }
    }

    // MARK: Hover chrome

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInActiveApp])
    }

    public override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateToolbarVisibility(animated: true)
    }

    public override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateToolbarVisibility(animated: true)
    }

    /// The handle (or a keyboard release) brings the bar back; it stays up for ``revealHold``, or while the pointer is in.
    func revealToolbar() {
        revealedUntilIdle = true
        revealTimer.schedule(after: Self.revealHold) { @MainActor [weak self] in
            guard let self else { return }
            // A toolbar menu open: keep the bar a while longer.
            if RunLoop.main.currentMode == .eventTracking {
                revealToolbar()
                return
            }
            revealedUntilIdle = false
            updateToolbarVisibility(animated: true)
        }
        updateToolbarVisibility(animated: true)
    }

    /// ⌃⌥⎋ released the keyboard: the bar comes back when the reveal brings it back on a release.
    func revealToolbarAfterRelease() {
        guard Self.topBar.releaseReveals else { return }
        revealToolbar()
    }

    /// Whether the bar stays up now (Rust's `viewerLook.toolbarPinned`): a card, the pointer over the pane, Keep
    /// Toolbar Shown, or a reveal that never hides.
    private var toolbarPinned: Bool {
        guard let state else { return true }
        return RemoteTopBarRules.pinned(reveal: "", isLive: state.sessionState == .streaming, hasFrame: state.hasFrame,
                                        hasCard: state.pinsToolbar, pointerAtTop: isHovering,
                                        keptShown: keepsToolbarShown) ?? true
    }

    private func updateToolbarVisibility(animated: Bool) {
        let visible = showsChrome && (revealedUntilIdle || toolbarPinned)
        // The handle shows while the bar is faded over a live picture, where the reveal has one.
        let hideHandle = visible || !showsChrome || !Self.topBar.handle || state?.sessionState != .streaming
        if handle.isHidden != hideHandle {
            handle.isHidden = hideHandle
            layoutGeneration &+= 1
            if !hideHandle { needsLayout = true }
        }
        let target: CGFloat = visible ? 1 : 0
        // A transparent toolbar must not take clicks meant for the host, but it is never hidden:
        // a hidden view leaves the Accessibility tree, and VoiceOver could not reach Take over.
        // A faded toolbar's controls refuse focus; one that holds it (a Take over click) hands it to the capture view.
        if !visible, toolbar.holdsFocus { FocusRoute(.system, "the remote desktop toolbar hid").moveKeyboard(in: window, to: capture) }
        toolbar.isRevealed = visible
        guard toolbar.alphaValue != target else { return }
        guard animated else {
            toolbar.alphaValue = target
            return
        }
        Motion.overlays.animate(visible ? .fadeIn : .fadeOut, in: self, { toolbar.animator().alphaValue = target })
    }

    // MARK: Layout

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    public override func layout() {
        super.layout()
        let handleTopInset = Metrics.space1
        let toolbarHeight = RemoteHoverToolbar.height
        let indicatorHeight = RemoteUpstreamIndicator.height
        let key = LayoutKey(
            bounds: bounds,
            contentGeneration: layoutGeneration,
            connectingCardID: connectingCard.map(ObjectIdentifier.init),
            handleHidden: handle.isHidden,
            bannerHidden: banner.isHidden,
            cardHidden: card.isHidden,
            indicatorHidden: upstreamIndicator.isHidden,
            handleTopInset: handleTopInset,
            toolbarHeight: toolbarHeight,
            indicatorHeight: indicatorHeight
        )
        guard lastLayoutKey != key else { return }
        lastLayoutKey = key
        place(video, bounds)
        place(capture, bounds)
        if let connectingCard { place(connectingCard, bounds) }
        cursor.update()
        let inset = Self.toolbarInset
        let toolbarWidth = min(toolbar.fittingWidth, bounds.width - inset * 2)
        place(toolbar, CGRect(x: ((bounds.width - toolbarWidth) / 2).rounded(), y: inset,
                              width: max(toolbarWidth, 0), height: toolbarHeight))
        let handleSize = RemoteTopBarHandle.size
        place(handle, CGRect(x: ((bounds.width - handleSize.width) / 2).rounded(), y: handleTopInset,
                             width: handleSize.width, height: handleSize.height))
        let bannerSize = banner.fittingContentSize
        let bannerWidth = min(bannerSize.width, bounds.width - inset * 2)
        place(banner, CGRect(x: ((bounds.width - bannerWidth) / 2).rounded(), y: toolbar.frame.maxY + inset,
                             width: max(bannerWidth, 0), height: bannerSize.height))
        // The upstream indicator: bottom left, never hover-only.
        let indicatorWidth = min(upstreamIndicator.fittingWidth, bounds.width - inset * 2)
        place(upstreamIndicator, CGRect(x: inset, y: bounds.height - inset - indicatorHeight,
                                        width: max(indicatorWidth, 0), height: indicatorHeight))
        let cardSize = card.fittingContentSize
        let cardWidth = min(max(cardSize.width, 300), bounds.width - inset * 2)
        place(card, CGRect(x: ((bounds.width - cardWidth) / 2).rounded(), y: ((bounds.height - cardSize.height) / 2).rounded(),
                           width: max(cardWidth, 0), height: cardSize.height))
        onLayoutFrames?()
    }
}

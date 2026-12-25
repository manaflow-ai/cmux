import AppKit
import CmuxNextAgentPane
import CmuxNextApps
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextHistory
import CmuxNextLayout
import CmuxNextSidebar
import CmuxNextTerminal
import Observation

/// Window root: sidebar, titlebar, backdrop material, and workspace content host.
final class WindowRootView: NSView, WindowSurfacePainting, PaintHoldHosting {
    let titlebar = TitlebarView()
    let backdropView: WindowMaterialView
    let reduceTransparency: @MainActor () -> Bool
    let applyWindowBlur: @MainActor (NSWindow, Int) -> Void
    let contentHost = MainPaneCardView(frame: .zero)
    let mainPaneShade = MainPaneChromeShadeView(frame: .zero)
    var mainPaneEdges: [NSLayoutConstraint] = []
    private var mainPaneObservation: OwnedTask?
    let cornerFlush = CornerFlushChrome(frame: .zero)
    let sidebar: SidebarContainerView
    let contentMotion = ContentAreaMotion()
    var sidebarSide: SidebarSide = .left { didSet { if sidebarSide != oldValue { applySidebarSide() } } }
    var sidePins: [SidebarSide: [NSLayoutConstraint]] = [:]
    private var placementObservation: OwnedTask?
    private var titleHeight: NSLayoutConstraint?
    private var titleLeadingReserve: NSLayoutConstraint?
    private var tokenObservation: OwnedTask?
    private var displayOptionsObserver: MainActorObservation?
    private(set) weak var content: NSView?
    let titlebarBandBlocker = TitlebarDragBlocker(frame: .zero)
    let toolbarBand = TitlebarToolbarBand(frame: .zero)
    let titlebarRevealRegion = PassThroughView(frame: .zero)
    let trafficLightsGlass = TrafficLightsPatch(frame: .zero)
    private(set) lazy var titlebarReveal = HoverReveal(region: titlebarRevealRegion)
    var sidebarHoverHold: HoverReveal.Hold?
    var sidebarHidden = false {
        didSet {
            toolbarBand.showSidebarState(hidden: sidebarHidden)
            if sidebarHidden { endSidebarHoverHold() }
            collapsedBand.setSidebarHidden(sidebarHidden)
            applyTitlebarButtonsMode()
            if sidebarHidden != oldValue { needsLayout = true }
        }
    }
    let collapsedBand: CollapsedBandReveal
    let sidebarFloat: SidebarFloat
    var presentsPage = false { didSet { if presentsPage != oldValue { applyPagePresentation() } } }
    lazy var pagePresentationPins: [NSLayoutConstraint] = [
        contentHost.leadingAnchor.constraint(equalTo: leadingAnchor), contentHost.trailingAnchor.constraint(equalTo: trailingAnchor),
        contentHost.topAnchor.constraint(equalTo: topAnchor), contentHost.bottomAnchor.constraint(equalTo: bottomAnchor),
    ]
    var pagePresentationHidden: [NSView] = []

    init(sidebar: SidebarContainerView, activeLook: ActiveLookScope? = nil,
         reduceTransparency: @escaping @MainActor () -> Bool = { ReduceTransparency.shared.isEnabled },
         applyWindowBlur: @escaping @MainActor (NSWindow, Int) -> Void = { $0.setBackgroundBlurRadius($1) },
         revealClock: any Clock<Duration> = ContinuousClock()) {
        (self.sidebar, backdropView) = (sidebar, WindowMaterialView(frame: .zero, images: .shared, activeLook: activeLook, fillsWindow: true))
        collapsedBand = CollapsedBandReveal(clock: revealClock)
        sidebarFloat = SidebarFloat(container: sidebar, clock: revealClock)
        self.reduceTransparency = reduceTransparency
        self.applyWindowBlur = applyWindowBlur
        super.init(frame: NSRect(x: 0, y: 0, width: 1100, height: 720))
        wantsLayer = true
        backdropView.frame = bounds
        backdropView.autoresizingMask = [.width, .height]
        addSubview(backdropView)
        mainPaneShade.frame = bounds
        mainPaneShade.autoresizingMask = [.width, .height]
        addSubview(mainPaneShade)
        for view in [contentHost, titlebar] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        addSubview(sidebar)
        addSubview(titlebarBandBlocker)
        addSubview(trafficLightsGlass)
        addSubview(toolbarBand)
        addSubview(titlebarRevealRegion)
        let titleHeight = titlebar.heightAnchor.constraint(equalToConstant: 0)
        let titleLeadingReserve = titlebar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Metrics.trafficLightInset)
        mainPaneEdges = [contentHost.topAnchor.constraint(equalTo: titlebar.bottomAnchor),
                         contentHost.bottomAnchor.constraint(equalTo: bottomAnchor)]
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: bottomAnchor),
            titlebar.topAnchor.constraint(equalTo: topAnchor),
            titleHeight,
            // When the sidebar hides, the title stops clear of the traffic
            // lights while the content below reaches the window edge.
            titleLeadingReserve,
        ] + mainPaneEdges)
        // The first window opens on the configured side (no move after).
        sidebarSide = DesignSettings.shared.sidebarSide
        sidebar.side = sidebarSide
        sidebar.sidebarView.spacesPosition = DesignSettings.shared.spacesPosition
        sidebar.sidebarView.spacesVisibility = DesignSettings.shared.spacesVisibility
        sidePins = SidebarSide.pins(sidebar: sidebar, content: contentHost, title: titlebar, in: self)
        NSLayoutConstraint.activate(sidePins[sidebarSide] ?? [])
        self.titleHeight = titleHeight
        self.titleLeadingReserve = titleLeadingReserve
        applyTokens()
        setUpTitlebarReveal()
        setUpCollapsedBandReveal()
        sidebarFloat.install(in: self) { [weak self] in
            if let self, sidebarHidden, !sidebar.model.isFloating { endSidebarHoverHold() } // an ended float leaves no hover
            self?.applySidebarRail()
        }
        tokenObservation = Task { [weak self] in
            for await _ in ObservationStream({ [Metrics.titlebarHeight, Metrics.tabStripHeight, Metrics.trafficLightInset,
                                           TopRowSpacing.buttonSide, Metrics.space2, Metrics.space3] + TitlebarBandButton.lookMetrics + [
                                           DesignSettings.shared.titlebar == .minimal ? 1 : 0,
                                           DesignSettings.shared.titlebarButtons == .hover ? 1 : 0,
                                           DesignSettings.shared.sidebarSections.hidesControlsUntilHover ? 1 : 0,
                                           DesignSettings.shared.sidebarSections.floatOnHover ? 1 : 0,
                                           DesignSettings.shared.tabBarPosition == .bottom ? 1 : 0, OmnibarPlacement.current == .compact ? 1 : 0] }) {
                self?.applyTokens()
                self.map { $0.applyTitlebarButtonsMode(); TitlebarBandButton.relayoutAll(in: $0) } // a look's button gap and corner too
            }
        }.owned()
        placementObservation = observePlacement().owned()
        contentHost.onFrameChange = { [weak self] in
            self?.updateMainPaneShade()
            self?.onMainPaneMove?()
        }
        wireContentAreaMotion()
        applyMainPane()
        mainPaneObservation = observeMainPane().owned()
        // queue: .main: the workspace center may post off main; a selector
        // into this main-actor view trapped there.
        displayOptionsObserver = MainActorObservation(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
            self?.themeDidChange()
        }
        themeDidChange()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var titlebarStyle: TitlebarStyle { DesignSettings.shared.titlebar }

    /// Minimal: no strip, and the sidebar header is as tall as the tab
    /// strip, so the list starts level with the panes' content.
    func applyTokens() {
        let minimal = titlebarStyle == .minimal
        titleHeight?.constant = minimal ? 0 : Metrics.titlebarHeight
        titleLeadingReserve?.constant = Metrics.trafficLightInset
        titlebar.isHidden = minimal || presentsPage
        sidebar.sidebarView.titlebarHeightOverride = minimal ? Metrics.tabStripHeight : Metrics.titlebarHeight
        needsLayout = true
    }

    /// A view shown in the top row after the traffic lights while
    /// `showsTitlebarBadge` (the incognito badge when the sidebar, whose
    /// header shows it otherwise, is hidden). Strips under it start after it
    /// (`TitlebarAccessoryHosting`).
    var titlebarBadge: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let titlebarBadge {
                titlebarBadge.translatesAutoresizingMaskIntoConstraints = true
                addSubview(titlebarBadge, positioned: .above, relativeTo: nil)
            }
            needsLayout = true
        }
    }

    var showsTitlebarBadge = false {
        didSet { if oldValue != showsTitlebarBadge { needsLayout = true } }
    }
    /// The host pressure indicator after the band and the badge, then the extensions' status items (`layoutTitlebarAccessories`).
    var hostPressureIndicator: NSView? { didSet { oldValue?.removeFromSuperview(); hostPressureIndicator.map { addSubview($0, positioned: .above, relativeTo: nil) }; needsLayout = true } }
    var extensionStatusStrip: AppStatusStripView? { didSet { oldValue?.removeFromSuperview(); extensionStatusStrip.map { addSubview($0, positioned: .above, relativeTo: nil) }; needsLayout = true } }
    /// Swift live mode's "Live mode" mark, last in the top row (`layoutTitlebarAccessories`).
    var liveModeBadge: NSView? { didSet { oldValue?.removeFromSuperview(); liveModeBadge.map { addSubview($0, positioned: .above, relativeTo: nil) }; needsLayout = true } }

    var onHintGeometryChange: (() -> Void)?
    /// Called from layout when the band's presence changed, so strips under
    /// the top row recompute their inset in the same layout pass.
    var onToolbarBandPresenceChange: (() -> Void)?
    /// The toolbar band at its widest in window coordinates, at the last layout (`titlebarAccessoryReserve`): where a
    /// hover opens it to, also while it is closed (`TitlebarBandTrail.reach`).
    var toolbarBandReserve: CGRect? { didSet { if toolbarBandReserve != oldValue { onToolbarBandPresenceChange?() } } } // the address field's layout changed: what keeps clear places again
    /// The main pane card moved or resized (every frame of a sidebar slide, its last included).
    var onMainPaneMove: (() -> Void)?

    /// Work after the window's layout pass (`ShellWindow.layoutIfNeeded`),
    /// when every frame is final: the agent cursor goes back on top after a
    /// reorder that added no view (no add hook ran), and the sidebar stays
    /// above Chromium pages and pane overlays (R126) as an occluder of the
    /// window's overlay host. The sidebar's resize band gets a catcher panel
    /// above pages, like a pane divider's hit area. The lights only after a pass that laid out a view (`placesTrafficLights`).
    func windowDidLayout(placesTrafficLights: Bool = true) {
        (window as? ShellWindow)?.overlayLayer.setSidebarResizeBand(sidebar.resizeBandInWindow) // before the guard: needs no overlay host
        if placesTrafficLights, let window { TrafficLightsLine.apply(in: window) } // AppKit's own titlebar layout in this pass put them back at its place
        guard let window, let host = WindowOverlayHost.existingHost(for: window) else { return }
        host.repairAgentCursorOrder()
        host.setOccluder(id: "sidebar", rect: sidebar.occluderRectInWindow)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        sidebar.routePaneReach(super.hitTest(point), at: convert(point, from: superview), in: self)
    }

    override func layout() {
        let liveStart = ResizeStepTimes.startIfLive(window?.inLiveResize) // a resize step's phase, the sidebar's and card's inside
        defer { onHintGeometryChange?(); ResizeStepTimes.recordLive("window_root_layout", since: liveStart) }
        if let window { TrafficLightsLine.apply(in: window) } // First: the rest reads the lights, now on the top row's line.
        // Before the pass solves the constraints: the lights' frame does not depend on it, and a top set after
        // `super.layout()` showed only on the next pass (bottom tab bars' card sat under the lights until a relayout).
        updateMainPaneTopInset()
        super.layout()
        // Inside the window's layout pass the cursor order and the sidebar
        // occluder wait for its end (`windowDidLayout`): both change other
        // windows (overlay panel, pages) or this view's subviews.
        if (window as? ShellWindow)?.isInLayoutPass != true { windowDidLayout() }
        TitlebarDragPolicy.layoutBandBlocker(titlebarBandBlocker, in: self)
        // Every frame is final here: the shade follows the card even when the
        // shade's own autoresizing landed after the card's frame change.
        updateMainPaneShade()
        sidebar.updateResizeLine(cardMaxY: contentHost.frame.maxY)
        // The band starts after the traffic lights (on the top row's line, `TrafficLightsLine`) and is
        // as wide as the sidebar's on-screen share: 0 wide, with no gap
        // after the lights, while the sidebar is hidden (cx-uxdr).
        let rowHeight = titlebarStyle == .minimal ? Metrics.tabStripHeight : Metrics.titlebarHeight
        var (lightsMaxX, lead, midY) = (CGFloat(0), Metrics.space3, bounds.maxY - rowHeight / 2)
        if let window, let lights = WindowTitlebar.trafficLightsFrame(in: window) {
            (window as? ShellWindow)?.noteTrafficLights(lights)
            let local = convert(lights, from: nil)
            // One ink gap before the toggle's glyph and between glyphs (`TopRowSpacing.glyphGap`).
            (lightsMaxX, lead, midY) = (local.maxX, TopRowSpacing.leadingGap(gap: TopRowSpacing.glyphGap, leadingInk: toolbarBand.slots().leadingInk), local.midY)
        }
        if let window, let line = WindowTitlebar.topRowLine(in: window) { midY = bounds.maxY - line.centerY } // full screen too (no lights)
        let presence = toolbarBandPresence, trail = OmnibarPlacement.bandTrailPresence(band: presence, sidebar: sidebar.onScreenShare)
        let bandHeight = TopRowSpacing.buttonSide
        let fullBand = CGRect(x: lightsMaxX + lead, y: midY - bandHeight / 2,
                              width: toolbarBand.slots().width, height: bandHeight)
        let presenceChanged = toolbarBand.presence != presence || toolbarBand.trail.presence != trail
        (toolbarBand.presence, toolbarBand.trail.presence, toolbarBand.trail.showsWithSidebar) = (presence, trail, OmnibarPlacement.current == .compact)
        let targetScale = PaneTargetGeometry.resolvedScale(windowScale: window?.backingScaleFactor)
        toolbarBand.frame = WindowTitlebar.alignedFrame(CGRect(x: lightsMaxX + lead * presence, y: fullBand.minY,
                                                              width: toolbarBand.trail.bandWidth(toolbarBand.slots(), band: presence), height: bandHeight),
                                                       scale: targetScale)
        // A right sidebar's header is clear of the traffic lights and the band.
        // The reserve is the full band, so the header does not reflow while
        // the sidebar slides out.
        let alignedFullBand = WindowTitlebar.alignedFrame(fullBand, scale: targetScale), fullBandMaxX = alignedFullBand.maxX
        toolbarBandReserve = convert(alignedFullBand.divided(atDistance: TitlebarBandTrail.reach(toolbarBand.slots(), sidebarHidden: sidebarHidden), from: .minXEdge).slice, to: nil)
        let (left, bandEdge) = (sidebarSide == .left, convert(toolbarBand.frame, to: nil).maxX + Metrics.space2) // the band's edge as it closes up
        sidebar.sidebarView.followToolbarBand(windowControls: left, reserve: left ? fullBandMaxX + Metrics.space2 : Metrics.space3, edgeInWindow: left ? bandEdge : nil)
        if presenceChanged { onToolbarBandPresenceChange?() }
        let slots = toolbarBand.slots(), toggle = slots.frames.first.map { $0.x + $0.width } ?? 0
        layoutTitlebarReveal(rowHeight: rowHeight, openForwardMaxX: alignedFullBand.minX + slots.width, openToggleMaxX: alignedFullBand.minX + toggle)
        sidebarFloat.layout(in: self, rowHeight: rowHeight, sidebarHidden: sidebarHidden, side: sidebarSide, cornerRadius: mainPaneCornerRadius)
        layoutTitlebarAccessories(midY: midY)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // Pixel-aligned titlebar frames depend on the window's current scale. A
        // display move can change it without changing the view bounds, so mark
        // the whole chrome for a fresh layout instead of leaving half-point
        // edges until the next unrelated token update.
        needsLayout = true
    }

    /// Called after `show(_:)` swaps the content (a top page or a workspace).
    var onContentChange: (() -> Void)?
    /// A workspace's view is about to hide while still on screen (`AgentPanePictures.willHide`, #56159).
    var willHideWorkspace: ((NSView) -> Void)?
    var keepsVisible: ((NSView) -> Bool)? // views staying on screen in a dock/stage must not be withdrawn (#74660)
    var arrangedFrame: ((NSView) -> CGRect?)? // where the arrangement puts a view `show` shows beside a Dock; nil: the whole area

    /// Keeps the outgoing content until its unpainted pages paint, or show their pictures after two frames of its screen.
    let paintHold = PanePaintHold(owner: "window.paint-hold", frames: 2)

    /// Replaces the shown content. A workspace's view stays in the window, hidden (its controller
    /// keeps it mounted and removes it at teardown), so a switch moves no view out of the window or
    /// back: no window re-entry, no observer churn (I6). Other content leaves. A top page that has not
    /// painted (a transparent web view) shows once it paints; the outgoing content stays until
    /// then, as in a pane (no-flicker audit).
    func show(_ view: NSView) {
        guard content !== view else { return }
        let previous = content
        // While an earlier swap waits, the view on screen is the one it keeps.
        let outgoing = paintHold.kept ?? previous
        let arranged = arrangedFrame?(view), frame = arranged ?? contentHost.bounds // sized where it stays: no full-width frame beside a Dock
        let targetScale = PaneTargetGeometry.resolvedScale(windowScale: window?.backingScaleFactor)
        let workspaceView = view as? WorkspaceContentView
        workspaceView?.pendingRevealTarget = (size: frame.size, scale: targetScale)
        defer { workspaceView?.pendingRevealTarget = nil }
        let holds = PanePaintHold.holds(view, replacing: outgoing)
        content = view
        if holds, paintHold.kept != nil {
            // The page that never showed leaves; the kept view stays for this hold.
            paintHold.handOff(remove: withdraw)
        } else {
            // The earlier swap ends now; a view it kept that is shown again
            // stays (no detach of its panes).
            paintHold.end()
            if !holds {
                for case let old? in [previous, outgoing] where old !== view && keepsVisible?(old) != true { withdraw(old) }
            }
        }
        (view as? any RevealPreparable)?.prepareForReveal(targetRect: frame, scale: targetScale)
        if view.frame != frame { view.frame = frame }
        if view.superview !== contentHost { contentHost.addSubview(view) }
        view.autoresizingMask = arranged == nil ? [.width, .height] : [] // the arrangement sizes it on every resize
        // Unparked while still hidden, so the subtree hears only the unhide.
        workspaceView?.setParked(false)
        view.isHidden = false
        notifyContentAreaMotionIfActive(for: view)
        let paneCards = (view as? WorkspaceContentView)?.layoutView as? any PaneCardSource
        if holds, let outgoing {
            paintHold.begin(outgoing: outgoing, incoming: view, in: contentHost, release: { [weak self] outgoing in
                guard let self, outgoing.superview === contentHost, outgoing !== content, keepsVisible?(outgoing) != true else { return }
                withdraw(outgoing)
            }, ended: { [weak self, weak view] in
                // The shade cuts out the panes on screen: the incoming workspace's once it shows.
                guard let self, let view, view === content else { return }
                mainPaneShade.paneCards = paneCards
                cornerFlush.paneCards = paneCards
            })
        } else {
            mainPaneShade.paneCards = paneCards
            cornerFlush.paneCards = paneCards
        }
        // A workspace's theme scope inherits this window's room theme.
        view.reparentRootedThemeScope()
        onContentChange?()
        sidebarFloat.reconcile() // Home may have come or gone
    }

    /// Takes `view` off screen: a workspace hides in place, sized only when shown again (no layout
    /// while hidden); the keyboard leaves it (the focus model re-applies its target, as when a view
    /// leaves the window). Other content leaves the window.
    private func withdraw(_ view: NSView) {
        guard view is WorkspaceContentView, view.superview === contentHost else { return view.removeFromSuperview() }
        if !view.isHidden { willHideWorkspace?(view) }
        if !view.handKeyboardToWindow(), let window {
            // A field editor that refuses to resign while it validates: end the edit, then resign.
            window.endEditing(for: nil)
            FocusRoute(.system, "a withdrawn view gives up the keys").moveKeyboard(in: window, to: nil)
        }
        view.isHidden = true
        // Parked once hidden: the hidden subtree hears nothing more.
        (view as? WorkspaceContentView)?.setParked(true)
        view.autoresizingMask = []
    }

    /// Paints only this view. The window's opacity and background are set by
    /// `applyBackdrop(to:)` before the window installs this view: AppKit
    /// calls this hook from inside `NSWindow.contentView`'s setter, and a
    /// window background change there drops the theme frame's backdrop view
    /// that the setter places the content relative to, so the content lands
    /// above the titlebar and its opaque layer hides the traffic lights
    /// (nxdog12).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        paintBackground()
        applyMainPane() // the window's lit rim (`Metrics.windowEdgeInset`) depends on the window
    }

    /// A later subview must not cover the window's agent cursor while it
    /// lives here (the overlay panel is detached): the host raises it again.
    /// The positioned add places the view after `didAddSubview`, so it
    /// raises once more when the add returns.
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if let window { WindowOverlayHost.existingHost(for: window)?.contentViewDidAddSubview(subview) }
    }

    /// A `subviews =` assignment adds through no hook above.
    override var subviews: [NSView] {
        didSet { if let window { WindowOverlayHost.existingHost(for: window)?.repairAgentCursorOrder() } }
    }

    override func addSubview(_ view: NSView, positioned place: NSWindow.OrderingMode, relativeTo otherView: NSView?) {
        super.addSubview(view, positioned: place, relativeTo: otherView)
        if let window { WindowOverlayHost.existingHost(for: window)?.contentViewDidAddSubview(view) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        themeDidChange()
    }

    /// Surface color plus window opacity: a translucent background
    /// (`background-opacity`, `background-blur`, or cmux.json's
    /// `appearance.backgroundOpacity` and `appearance.backgroundBlur`)
    /// makes the whole window one material with the theme tint over it
    /// (`WindowBackdrop`). Re-run on theme and Reduce Transparency changes.
    func themeDidChange() {
        paintBackground()
        updateMainPaneShade()
        if let window { applyBackdrop(to: window) }
    }

    // The window's own background, opacity and blur are in
    // `WindowRootView+Surface`.
}

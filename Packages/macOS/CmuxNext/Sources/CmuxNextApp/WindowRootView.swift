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

/// Window content: the sidebar flush on the leading edge (traffic lights sit
/// on its top), or on the trailing edge (`sidebar.side`, R109; the traffic
/// lights then sit over the top-left tab strip), and the workspace layout
/// beside it. `window.titlebar`
/// "minimal" (the default) has no titlebar strip: the layout reaches the
/// window's top edge, the traffic lights sit in the top row (the sidebar
/// header, or with the sidebar hidden the top-left tab strip, which starts
/// after them), and that row's empty space moves the window. "standard"
/// adds a compact titlebar across the content column with the workspace
/// name. Every surface is the one surface token
/// (`Palette.surfaceBackground`), so sidebar, titlebar, tab strip and
/// terminal read as one sheet with no panel edges or seams. In a
/// translucent window that sheet is one material with one theme tint
/// (`backdropView`, the bottom subview) and everything above it is clear.
final class WindowRootView: NSView, WindowSurfacePainting, PaintHoldHosting {
    let titlebar = TitlebarView()
    /// The window's one material and tint (`WindowBackdrop`); its glass keeps the key look through `activeLook`.
    let backdropView: WindowMaterialView
    /// Whether Reduce Transparency is on (tests pin it; the host setting
    /// differs between machines). Internal, not private: the painting itself
    /// is in `WindowRootView+Surface`.
    let reduceTransparency: @MainActor () -> Bool
    /// Sets the window's behind-window blur radius (tests record it).
    /// Internal for the same reason as `reduceTransparency`.
    let applyWindowBlur: @MainActor (NSWindow, Int) -> Void
    /// The workspace content: the curved main pane, inset and rounded
    /// (cx-rkgu), or edge to edge.
    let contentHost = MainPaneCardView(frame: .zero)
    /// The shade over the chrome around the curved main pane.
    let mainPaneShade = MainPaneChromeShadeView(frame: .zero)
    /// The content host's top and bottom pins (the side pins are in
    /// `sidePins`); their constants are the main pane's gutter.
    var mainPaneEdges: [NSLayoutConstraint] = []
    private var mainPaneObservation: Task<Void, Never>?
    let cornerFlush = CornerFlushChrome(frame: .zero)
    let sidebar: SidebarContainerView
    /// The layout roots that took the sidebar's width motion as a content-area resize (`WindowRootView+ContentAreaMotion`):
    /// its landing ends it in each of them, even one a workspace switch hid meanwhile.
    var contentAreaMotionRoots = NSHashTable<LayoutRootView>.weakObjects()
    /// The edge the sidebar sits on (`sidebar.side`, R109).
    var sidebarSide: SidebarSide = .left {
        didSet { if sidebarSide != oldValue { applySidebarSide() } }
    }
    /// The sidebar, content and title pins of each side (`applySidebarSide`).
    var sidePins: [SidebarSide: [NSLayoutConstraint]] = [:]
    private var placementObservation: Task<Void, Never>?
    private var titleHeight: NSLayoutConstraint?
    private var titleLeadingReserve: NSLayoutConstraint?
    private var tokenObservation: Task<Void, Never>?
    private var displayOptionsObserver: MainActorObservation?
    private(set) weak var content: NSView?
    /// Empties AppKit's titlebar drag region: the window moves only through
    /// `TitlebarDragPolicy` (`ShellWindow.sendEvent`).
    let titlebarBandBlocker = TitlebarDragBlocker(frame: .zero)
    /// The top-left toolbar band (R68): the static sidebar toggle, above
    /// the sidebar so it takes clicks while the sidebar animates.
    let toolbarBand = TitlebarToolbarBand(frame: .zero)
    /// The top row the title bar buttons reveal over (R83): full width,
    /// takes no clicks.
    let titlebarRevealRegion = PassThroughView(frame: .zero)
    /// A patch under the traffic lights that fades in with the buttons. It
    /// is a theme fill, not a second glass material: the window keeps its
    /// one root material (WindowRootMaterialTests).
    let trafficLightsGlass = TrafficLightsPatch(frame: .zero)
    /// The sidebar toggle, Back, Forward and the glass patch. With the
    /// sidebar open they show (unless Minimal Mode or `sidebar.controlsOnHover`); with it
    /// hidden, `window.titlebarButtons` hover hides them until the top row is
    /// hovered (`applyTitlebarButtonsMode`).
    private(set) lazy var titlebarReveal = HoverReveal(region: titlebarRevealRegion)
    /// Held while the pointer is over the sidebar (its chrome reveal).
    var sidebarHoverHold: HoverReveal.Hold?
    /// The sidebar is hidden (WindowController follows the sidebar model).
    /// The toggle's glyph follows; the band's width follows the sidebar's
    /// on-screen width instead (`toolbarBandPresence`).
    var sidebarHidden = false {
        didSet {
            toolbarBand.showSidebarState(hidden: sidebarHidden)
            if sidebarHidden { endSidebarHoverHold() } // before the band hears of it: no hover holds a hidden sidebar (msg 29542)
            collapsedBand.setSidebarHidden(sidebarHidden)
            applyTitlebarButtonsMode()
            // With tab bars at the bottom the card's top follows who holds the lights (`mainPaneTopInset`).
            if sidebarHidden != oldValue { needsLayout = true }
        }
    }
    /// Opens the collapsed band while the top-left corner is hovered.
    let collapsedBand: CollapsedBandReveal
    let sidebarFloat: SidebarFloat // the hidden sidebar floats from the window's edge (`sidebar.floatOnHover`)
    /// A fullscreen page has the whole window (`WindowRootView+MainPane`): the content host
    /// fills it, and the chrome around it hides.
    var presentsPage = false {
        didSet { if presentsPage != oldValue { applyPagePresentation() } }
    }
    /// The content host's pins to the window's edges while `presentsPage`.
    lazy var pagePresentationPins: [NSLayoutConstraint] = [
        contentHost.leadingAnchor.constraint(equalTo: leadingAnchor), contentHost.trailingAnchor.constraint(equalTo: trailingAnchor),
        contentHost.topAnchor.constraint(equalTo: topAnchor), contentHost.bottomAnchor.constraint(equalTo: bottomAnchor),
    ]
    /// The chrome views `presentsPage` hid.
    var pagePresentationHidden: [NSView] = []

    /// - Parameter sidebar: The window's sidebar.
    /// - Parameter reduceTransparency: The user's Reduce Transparency
    ///   setting, read on every theme and display-options change.
    /// - Parameter applyWindowBlur: Sets the window's behind-window blur
    ///   radius (the backdrop's ``WindowBackdrop/windowBlurRadius``).
    /// - Parameter revealClock: Times the collapsed band's close delay.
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
        }
        placementObservation = observePlacement()
        contentHost.onFrameChange = { [weak self] in
            self?.updateMainPaneShade()
            self?.onMainPaneMove?()
        }
        wireContentAreaMotion()
        applyMainPane()
        mainPaneObservation = observeMainPane()
        // queue: .main: the workspace center may post off main; a selector
        // into this main-actor view trapped there.
        displayOptionsObserver = MainActorObservation(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
            self?.themeDidChange()
        }
        themeDidChange()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            tokenObservation?.cancel()
            placementObservation?.cancel()
            mainPaneObservation?.cancel()
        }
    }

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
            (lightsMaxX, lead) = (local.maxX, TopRowSpacing.leadingGap(gap: TopRowSpacing.glyphGap, leadingInk: toolbarBand.slots().leadingInk))
            midY = WindowTitlebar.topRowLine(in: window).map { bounds.maxY - $0.centerY } ?? local.midY
        }
        let presence = toolbarBandPresence, trail = OmnibarPlacement.bandTrailPresence(band: presence, sidebar: sidebar.onScreenShare)
        let bandHeight = TopRowSpacing.buttonSide
        let fullBand = CGRect(x: lightsMaxX + lead, y: midY - bandHeight / 2,
                              width: toolbarBand.slots().width, height: bandHeight)
        let presenceChanged = toolbarBand.presence != presence || toolbarBand.trail.presence != trail
        (toolbarBand.presence, toolbarBand.trail.presence, toolbarBand.trail.showsWithSidebar) = (presence, trail, OmnibarPlacement.current == .compact)
        toolbarBand.frame = WindowTitlebar.alignedFrame(CGRect(x: lightsMaxX + lead * presence, y: fullBand.minY,
                                                              width: toolbarBand.trail.bandWidth(toolbarBand.slots(), band: presence), height: bandHeight),
                                                       scale: window?.backingScaleFactor ?? 1)
        // A right sidebar's header is clear of the traffic lights and the band.
        // The reserve is the full band, so the header does not reflow while
        // the sidebar slides out.
        let alignedFullBand = WindowTitlebar.alignedFrame(fullBand, scale: window?.backingScaleFactor ?? 1), fullBandMaxX = alignedFullBand.maxX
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
    /// A workspace's view is about to hide (a switch to another workspace or a top page) while it is still on screen:
    /// its chats are pictured now, since a hidden chat never is (`AgentPanePictures.willHide`, #56159).
    var willHideWorkspace: ((NSView) -> Void)?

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
                for case let old? in [previous, outgoing] where old !== view { withdraw(old) }
            }
        }
        let frame = contentHost.bounds
        if view.superview !== contentHost {
            view.frame = frame
            contentHost.addSubview(view)
        } else if view.frame != frame {
            view.frame = frame
        }
        view.autoresizingMask = [.width, .height]
        // Unparked while still hidden, so the subtree hears only the unhide.
        (view as? WorkspaceContentView)?.setParked(false)
        view.isHidden = false
        let paneCards = (view as? WorkspaceContentView)?.layoutView as? any PaneCardSource
        if holds, let outgoing {
            paintHold.begin(outgoing: outgoing, incoming: view, in: contentHost, release: { [weak self] outgoing in
                guard let self, outgoing.superview === contentHost, outgoing !== content else { return }
                withdraw(outgoing)
            }, ended: { [weak self, weak view] in
                // The shade cuts out the panes on screen: the incoming workspace's once it shows.
                guard let self, let view, view === content else { return }
                mainPaneShade.paneCards = paneCards
            })
        } else {
            mainPaneShade.paneCards = paneCards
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

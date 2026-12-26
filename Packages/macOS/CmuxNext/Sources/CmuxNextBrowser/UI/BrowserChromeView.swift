public import AppKit; public import CmuxNextBrowserCore; public import CmuxNextWakeups
public import CmuxNextDesign
import CmuxNextIcons

/// A browser pane: toolbar, progress line, and tab content with find/prompt/error overlays.
public final class BrowserChromeView: NSView {
    public var tab: any BrowserTab { didSet { attach(tab, replacing: oldValue) } }
    public var handlesDefaultShortcuts = true
    public let extensionSlot = NSStackView()
    public let toolbarButtons = BrowserToolbarButtonsView()

    public let addressBar: AddressBarView
    /// Page Info, made when it first opens (`pageInfo`), and its command route (the App's registry).
    var pageInfoIfMade: PageInfoController?; public var makePageInfoWebContent: (@MainActor (BrowserChromeWebPage) -> (any BrowserChromeWebContent)?)?
    public var pageInfoCommandRouter: ((PageInfoCommand) -> Bool)? { didSet { pageInfoIfMade?.commandRouter = pageInfoCommandRouter } }

    /// Which part of the chrome holds a responder view.
    public enum Region: Hashable, Sendable {
        case addressBar
        case findBar
        case page
        /// Toolbar buttons, prompt bar, error page.
        case chrome
    }

    /// Browser focus mode (the page gets every key but app-level ones):
    /// a thin gray inset outline around the page and the omnibar's "Focus
    /// Mode" badge (classic cmux parity).
    public var showsFocusModeIndicator = false {
        didSet {
            guard showsFocusModeIndicator != oldValue else { return }
            if !showsFocusModeIndicator { focusModeExitArmed = false }
            contentContainer.layer?.borderWidth = Metrics.lineWidth(showsFocusModeIndicator ? 2 : 0)
            updateColors()
            updateFocusModeBadge()
        }
    }

    /// The first Escape of focus mode's Esc Esc exit was pressed: the badge
    /// reads "Esc again to exit".
    public var focusModeExitArmed = false {
        didSet { if focusModeExitArmed != oldValue { updateFocusModeBadge() } }
    }

    /// A click on the focus mode badge: the host leaves focus mode.
    public var onFocusModeBadgePress: (() -> Void)? {
        get { addressBar.focusModeBadgeView.onPress }
        set { addressBar.focusModeBadgeView.onPress = newValue }
    }

    private func updateFocusModeBadge() {
        addressBar.setFocusModeBadge(armed: showsFocusModeIndicator ? focusModeExitArmed : nil)
    }

    /// The arrow over the whole row (`OmnibarPointer`).
    let toolbar = ArrowCursorView()
    /// Fired when ``activeSiteChromeARGB`` changes so the pane's card rim adapts contrast.
    public var onSiteChromeARGBChange: ((UInt32?) -> Void)?
    lazy var siteChrome = BrowserChromeSiteTheme(chrome: self)
    public var activeSiteChromeARGB: UInt32? { siteChrome.activeARGB }
    let separator = NSView()
    /// Holds an optional bar under the toolbar (the bookmarks bar); zero high when empty.
    let accessoryBar = NSView()
    var accessoryHeight: CGFloat = 0
    let backButton: ChromeIconButton
    let forwardButton: ChromeIconButton
    let reloadButton: ChromeIconButton
    private let progressLine = ProgressLineView()
    /// Where `browser.showLoadingBar` is read; `render` reads it, so a Settings change shows at once.
    private let design: DesignSettings
    /// The page area: the page, docked DevTools and the page overlays. It is
    /// square; the pane's one rounded content area clips this whole view.
    let contentContainer = NSView()
    public var onPaneHeaderHeightChange: (() -> Void)?
    /// The page entered (true) or left (false) element fullscreen: the host may give it the whole
    /// screen, as Chrome does (`WindowController+FullScreen`).
    public var onContentFullscreenChange: ((Bool) -> Void)?
    private var reportedContentFullscreen = false
    /// The band under the toolbar rows for the pane's tab strip (R109).
    let headerBand = BrowserHeaderBand()
    /// The find pill and the prompt bar, made when each first shows (#32909).
    private(set) lazy var pageBars = BrowserPageBars(parent: self, page: contentContainer, edge: toolbarEdge, density: density) { [weak self] in
        self?.toolbarPosition ?? .top
    }
    private let promptDialogs = BrowserPromptDialogs()
    let pageStatus = PageStatusViews()
    lazy var pageOverlays = PageFloatingOverlays(page: contentContainer)
    /// The verification code suggestion under a page's code field, made on first use.
    var verificationSuggestionsIfMade: VerificationSuggestionController?
    /// Bound in setup (first read there), never an IUO.
    lazy var toolbarHeight: NSLayoutConstraint = density.bind(toolbar.heightAnchor.constraint(equalToConstant: 0)) { [weak self] in
        // A deallocated chrome view's constraint is never laid out again.
        guard let self else { return 0 }
        return isToolbarHidden ? 0 : currentToolbarHeight
    }
    private var observation: ObservationLoop?
    var boundState: BrowserChromeTabState?  // the tab state shown now (`bind(_:state:)`); nil: one page only
    var parksLeavingPage = false  // while `bind(_:state:)` switches: the leaving page stays, hidden
    /// A new tab of the pane waits for its page (`awaitNewTab()`): the bound tab's state is saved and its page hidden.
    public internal(set) var isAwaitingTab = false
    /// Prompts have their own loop: a state change (a title, progress) does not re-render the prompt
    /// bar, and a new prompt does not re-run the rest of the chrome.
    private var promptObservation: ObservationLoop?
    /// Follows the tab's hovered link (`renderLinkStatus`).
    private var linkStatusObservation: ObservationLoop?
    /// The address a page woken from hibernation slept on, shown until the
    /// woken page reports a real one (`holdAddress(whileWaking:)`).
    var wakingAddress: BrowserTabState?
    /// The shown tab's loads (history, finished pages, the https fallback): its own, or the bound tab's (`BrowserPageLoads`).
    var loads = BrowserPageLoads()
    private var showsStop = false
    var isToolbarHidden = false; var toolbarAnimationGeneration = 0
    private var findBarPresented = false; var findBarFadingOut = false; private var findBarGeneration = 0
    /// The key-resize hold this chrome follows its pane through (FRAME OWNER S3, `BrowserChromeView+PaneMotion`); nil at rest.
    var paneMotionHold: PaneMotionHold?
    /// The edge the toolbar rows sit on (`browser.toolbarPosition`); the pane sets it.
    public var toolbarPosition: ToolbarPosition = .top {
        didSet { if toolbarPosition != oldValue { applyToolbarPosition() } }
    }
    /// The constraints that put the toolbar rows, page and page bars at the top or bottom.
    let toolbarEdge = ToolbarEdgeConstraints()
    /// The pane shows its tab strip right above the toolbar (``ToolbarEdgeHosting/meetsTabStrip``): the bar's card reaches it.
    public var meetsTabStrip = false {
        didSet { if meetsTabStrip != oldValue { addressBar.needsLayout = true; needsLayout = true } }
    }
    /// A row hosted over another view (the New Tab page's): its card clip, its navigation, its field in the tab row.
    var hosted: HostedRow
    /// The person hid this tab's address bar row (Toggle Omnibar).
    public internal(set) var isOmnibarHidden = false
    let density = DensityBinding()
    lazy var extensionToolbar: ExtensionActionToolbar = {
        let toolbar = ExtensionActionToolbar(slot: extensionSlot)
        toolbar.onPinnedCountChange = { [weak self] in self?.applyToolbarLayout(); self?.needsLayout = true } // a field in the tab row reports the buttons' new width
        // An extension popup opened while the Extensions button is not placed anchors at More.
        toolbar.menuAnchor = { [weak self] in self?.toolbarButtons.anchor(for: .overflow) }
        return toolbar
    }()

    public var explicitBackingScale: CGFloat?
    /// R101: the toolbar height on this window's pixel grid (else the main screen's).
    var currentToolbarHeight: CGFloat {
        hosted.rowField.height ?? OmnibarStyle.toolbarHeight(scale: resolvedBackingScale)
    }

    /// Zoom per site (`SiteZoomLevels`).
    let siteZoom = SiteZoomFollower()
    var toolbarLayout = BrowserToolbarLayout(visiblePinned: ExtensionActionToolbar.maxVisible, showsForward: true)

    /// Omnibar editing boundaries. When set, the App owns focus: the chrome
    /// only loads a committed URL and never moves focus itself. When nil,
    /// commit and cancel return focus to the page.
    public var onOmnibarEvent: ((OmnibarEvent) -> Void)?

    /// Modified commits (Cmd-Enter) open elsewhere, nil: here; `loadOverride` true: the host served it (`cmux://history`).
    public var onOpenURL: ((URL, OmnibarDisposition) -> Void)?
    public var loadOverride: ((URL) -> Bool)?
    /// A committed URL loads in this tab (a typed navigation).
    public var onTypedCommit: (() -> Void)?

    /// Where finished page loads are recorded (omnibar history suggestions). On a pane's shared chrome this is the
    /// bound tab's (`BrowserChromeTabState.history`); set a tab's hooks on its state, never here.
    public var history: (any BrowserHistoryStore)? {
        get { loads.history }
        set { loads.history = newValue }
    }

    /// Closing the find bar or ending address bar editing hands the keyboard
    /// back to the page. When set, the host does it (a focus coordinator
    /// that also tracks Chromium page windows); else the chrome focuses the
    /// page itself.
    public var onReturnFocusToPage: (() -> Void)?
    public var machineBadge: ((URL?) -> (text: String, help: String)?)? { didSet { updateMachineBadge() } } // remote localhost
    /// Each page that finished loading, once per URL (the App's cookie import offer); the bound tab's, as `history`.
    public var onPageFinished: ((URL) -> Void)? {
        get { loads.onPageFinished }
        set { loads.onPageFinished = newValue }
    }

    /// - Parameter design: the settings the chrome follows live (`browser.showLoadingBar`); the
    ///   app's own by default, a fresh `DesignSettings()` in tests.
    public init(tab: any BrowserTab, suggestionEngine: OmniboxSuggestionEngine = OmniboxSuggestionEngine(),
                design: DesignSettings = .shared, navigation: Bool = true) {
        self.tab = tab
        hosted = HostedRow(showsNavigation: navigation)
        self.design = design
        addressBar = AddressBarView(suggestionEngine: suggestionEngine)
        // Chromium toolbar glyphs: plain arrows, not chevrons.
        backButton = ChromeIconButton(icon: .browserToolbarBack, label: Strings.back, action: nil, target: nil, toolbar: true, toolTip: false)
        forwardButton = ChromeIconButton(icon: .browserToolbarForward, label: Strings.forward, action: nil, target: nil, toolbar: true, toolTip: false)
        reloadButton = ChromeIconButton(icon: .browserToolbarReload, label: Strings.reload, action: nil, target: nil, toolbar: true, toolTip: false)
        super.init(frame: .zero)
        wantsLayer = true
        backButton.setAccessibilityIdentifier(BrowserChromeView.backIdentifier)
        forwardButton.setAccessibilityIdentifier(BrowserChromeView.forwardIdentifier)
        reloadButton.setAccessibilityIdentifier(BrowserChromeView.reloadIdentifier)
        addressBar.setAccessibilityIdentifier(BrowserChromeView.omnibarIdentifier)
        buildLayout()
        wireActions()
        attach(tab, replacing: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public func showFindBar() {
        let findBar = self.findBar, wasHidden = findBar.isHidden
        let needsFade = wasHidden || findBarFadingOut || findBar.alphaValue < 1
        findBarGeneration += 1; findBarPresented = true; findBarFadingOut = false
        if wasHidden { findBar.isHidden = false; findBar.alphaValue = 0 }
        if needsFade { Motion.overlays.animate(.fadeIn, in: findBar) { findBar.animator().alphaValue = 1 } }
        if wasHidden { updateOcclusion() }
        findBar.focus()
    }

    public func hideFindBar() {
        guard let findBar = pageBars.findBarIfMade, !findBar.isHidden, !findBarFadingOut else { return }
        findBar.stopFind(); findBarPresented = false; findBarFadingOut = true; findBarGeneration += 1; let gen = findBarGeneration
        Motion.overlays.animate(.fadeOut, in: findBar, { findBar.animator().alphaValue = 0 }, completion: { [weak self] in
            guard let self, self.findBarGeneration == gen, !self.findBarPresented else { return }
            self.findBarFadingOut = false; self.pageBars.findBarIfMade?.isHidden = true; self.updateOcclusion()
        })
        returnFocusToPage()
    }

    func returnFocusToPage() {
        if let onReturnFocusToPage { onReturnFocusToPage() } else { tab.setFocused(true) }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard handlesDefaultShortcuts, containsFirstResponder,
              let command = BrowserChromeCommand.matching(event) else {
            return super.performKeyEquivalent(with: event)
        }
        perform(command)
        return true
    }

    // MARK: Layout

    private func buildLayout() {
        for view in [toolbar, separator, accessoryBar, contentContainer, progressLine] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        toolbar.wantsLayer = true
        accessoryBar.wantsLayer = true
        separator.wantsLayer = true
        contentContainer.wantsLayer = true
        contentContainer.layer?.masksToBounds = true

        extensionSlot.orientation = .horizontal
        extensionSlot.setAccessibilityLabel(Strings.extensions)

        let navigation = hosted.group(of: [backButton, forwardButton, reloadButton])
        // NSStackView hugs through its own API, not content hugging. The
        // address bar has no intrinsic width and takes the remaining space.
        navigation.setHuggingPriority(.required, for: .horizontal)
        extensionSlot.setHuggingPriority(.required, for: .horizontal)
        addressBar.setContentHuggingPriority(.init(1), for: .horizontal)
        extensionSlot.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(navigation)
        toolbar.addSubview(addressBar)
        toolbar.addSubview(extensionSlot)
        toolbar.addSubview(toolbarButtons)

        addSubview(contentContainer)
        addSubview(toolbar)
        addSubview(separator)
        installAccessoryBar(below: separator)
        siteChrome.attachRoots()
        installHeaderBand(beside: accessoryBar)
        addSubview(progressLine)
        pageStatus.install(in: self, over: contentContainer) { [weak self] in self?.tab }

        _ = toolbarHeight  // binds it here, in the same order as before
        let scale = { [weak self] in self?.resolvedBackingScale ?? 2 }
        // From the top: toolbar, separator, accessory bar, band, page. From the bottom: the same
        // rows mirrored, the page on top (`ToolbarEdgeConstraints`).
        toolbarEdge.top += [
            toolbar.topAnchor.constraint(equalTo: topAnchor),
            density.bind(addressBar.topAnchor.constraint(equalTo: toolbar.topAnchor)) { [weak self] in
                self?.hosted.rowField.barTop ?? OmnibarStyle.barTop(scale: scale()) // R101 gaps; the tabs' top in the tab row
            },
            separator.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            progressLine.bottomAnchor.constraint(equalTo: separator.bottomAnchor),
            // The page starts under the header band (empty unless the pane's
            // tab bar sits below the toolbar, R109).
            contentContainer.topAnchor.constraint(equalTo: headerBand.guide.bottomAnchor),
            // Gives at a height under the rows' (a zero-size first layout), as the row's last link does.
            contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor).prioritized(.init(999)),
        ]
        toolbarEdge.bottom += [
            toolbar.bottomAnchor.constraint(equalTo: bottomAnchor),
            density.bind(addressBar.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor)) {
                -OmnibarStyle.barTop(scale: scale())
            },
            separator.bottomAnchor.constraint(equalTo: toolbar.topAnchor),
            progressLine.topAnchor.constraint(equalTo: separator.topAnchor),
            contentContainer.topAnchor.constraint(equalTo: topAnchor).prioritized(.init(999)),
            contentContainer.bottomAnchor.constraint(equalTo: headerBand.guide.topAnchor),
        ]
        toolbarEdge.activate(toolbarPosition)
        density.update { [extensionSlot, toolbarButtons] in
            extensionSlot.spacing = OmnibarStyle.buttonSpacing(scale: scale())
            toolbarButtons.spacing = OmnibarStyle.buttonSpacing(scale: scale())
            navigation.spacing = OmnibarStyle.buttonSpacing(scale: scale())
        }
        installNavigation(navigation, scale: scale)
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            toolbarHeight,
            hosted.rowField.keep(density.bind(extensionSlot.leadingAnchor.constraint(equalTo: addressBar.trailingAnchor)) { [weak self] in self.map { OmnibarStyle.toolbarZoneMargin(for: $0, scale: scale()) } ?? OmnibarStyle.barMargin(scale: scale()) }, of: self),
            density.bind(toolbarButtons.leadingAnchor.constraint(equalTo: extensionSlot.trailingAnchor)) { OmnibarStyle.buttonSpacing(scale: scale()) },
            // Just under required, the one link of the row that gives: a pane's content area starts at zero size, where
            // the row cannot fit. With every link required AppKit broke links inside the omnibar there and the long URL
            // then ran past the star to the window's edge once the pane was wide (BrowserToolbarZeroSizeTests).
            density.bind(toolbarButtons.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor).prioritized(.init(999))) { [weak self] in
                -(self?.hosted.rowField.trailing ?? OmnibarStyle.toolbarTrailingInset)
            },
            // On the omnibar's vertical center, wherever the row places the omnibar.
            toolbarButtons.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
            extensionSlot.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
            density.bind(extensionSlot.heightAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.buttonSize(scale: scale()) },
            // Soft minimums below the window's stay-put priority (500): the
            // omnibar never widens the pane or the window. BrowserToolbarLayout
            // hides extension buttons and Forward so these hold when possible.
            density.bind(addressBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 0).prioritized(.init(490))) {
                BrowserMetrics.minimumAddressWidth
            },
            density.bind(addressBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 0).prioritized(.init(480))) {
                OmnibarStyle.buttonSize(scale: scale())
            },

            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            // Subtle 1 px hairline under the omnibar on real web pages in Shell Islands whenever it sits in its own row below the tabs.
            density.bind(separator.heightAnchor.constraint(equalToConstant: 0)) { [weak self] in
                guard let self, !hosted.rowField.isNewTabRow, !hosted.rowField.inRow, !isToolbarHidden,
                      CornerFlush.isShellActive else { return 0 }
                return Metrics.lineWidth(1 / max(scale(), 1))
            },

            progressLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            progressLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            density.bind(progressLine.heightAnchor.constraint(equalToConstant: 0)) { BrowserMetrics.progressThickness },

            contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        pageBars.onCloseFind = { [weak self] in self?.hideFindBar() }
        // Re-read when an observed token changes (the flush corner's value among them). `render()` alone syncs the site's
        // color: read here, the tab's state would repaint the whole toolbar on every title and history change.
        density.update { [weak self] in
            guard let self else { return }
            updateColors()
            // A New Tab page places its hosted omnibar row from `toolbarRowHeight`, so ask it to re-lay out on density changes.
            (superview as? NewTabOmnibarRow)?.superview?.needsLayout = true
        }
        density.start()
    }

    private func wireActions() {
        backButton.action = #selector(goBack)
        forwardButton.action = #selector(goForward)
        installBackForwardMenus()
        reloadButton.target = self
        reloadButton.action = #selector(reloadOrStop)
        addressBar.onPageInfo = { [weak self] in self?.pageInfo.toggle() }
        // The omnibar's Annotate Page and Zoom pill buttons share the toolbar buttons' actions and follow their state.
        addressBar.onAnnotatePage = { [weak self] in self?.toolbarButtons.onPress?(.designMode) }
        addressBar.onZoomPress = { [weak self] _ in self?.toolbarButtons.onPress?(.zoom) }
        toolbarButtons.hidesZoomButton = true
        toolbarButtons.zoomPopoverAnchor = addressBar.zoomButton
        toolbarButtons.onFacts = { [weak self] facts in
            guard let self else { return }
            let active = toolbarButtons.tab ?? tab
            BrowserWakingAddress.syncAnnotatePage(on: self, tab: active, designMode: facts.designMode)
            let shown = BrowserWakingAddress.shownState(for: active.state, holding: wakingAddress)
            addressBar.setZoom(shown.zoom)
        }
        addressBar.onEvent = { [weak self] event in self?.omnibarEvent(event) }
        addressBar.pageTitle = { [weak self] in self?.tab.state.title ?? self?.wakingAddress?.title }
        addressBar.onTypedHTTPSUpgrade = { [weak self] url in
            guard let self else { return }
            loads.httpsFallback.expect(url, current: tab.state.loadError)
        }
    }

    private func omnibarEvent(_ event: OmnibarEvent) {
        performOmnibarEnd(event)
        if let onOmnibarEvent { return onOmnibarEvent(event) }
        switch event {
        case .didEndEditing(.commit), .didEndEditing(.open), .didEndEditing(.cancel), .didEndEditing(.keyword): returnFocusToPage()
        case .didBeginEditing, .didEndEditing(.blur), .didEndEditing(.switchToTab), .didOpenInBackground, .didEnterKeywordInBackground: break
        }
    }

    @objc private func goBack() { if !openHistoryEntryInNewTab(offset: -1, event: NSApp.currentEvent) { addressBar.revert(); tab.goBack() } }
    @objc private func goForward() { if !openHistoryEntryInNewTab(offset: 1, event: NSApp.currentEvent) { addressBar.revert(); tab.goForward() } }
    @objc private func reloadOrStop() { if showsStop { tab.stop() } else { addressBar.revert(); tab.reload() } }

    // MARK: Tab binding

    /// Binds `tab` in place of `old`; `tab` again (a tab switch to the same page) re-binds it under the new tab state.
    func attach(_ tab: any BrowserTab, replacing old: (any BrowserTab)?) {
        observation?.cancel()
        promptObservation?.cancel()
        linkStatusObservation?.cancel()
        // Another page in this toolbar: the held address was the old page's (a tab switch put back its own).
        if let old, old !== tab, !parksLeavingPage { wakingAddress = nil }
        siteZoom.follow(tab)
        if boundState == nil { loads.follow(tab) }  // a bound tab's loads follow it (`BrowserChromeTabState.loads`)
        let area = BrowserPageArea(container: contentContainer)
        if let old, old !== tab {
            area.leave(old.contentView, parks: parksLeavingPage)
            // A parked page carries no key-resize hold: the hold's end reaches only the shown page (one chrome per
            // pane), and the line below holds this page again if it shows while the hold still runs.
            (old.contentView as? any BrowserPagePaneMotionHolding)?.holdPage(for: nil)
        }
        pageInfoIfMade?.tabDidChange()
        area.show(tab.contentView)
        // A page that comes in while the chrome follows its pane through a key hold keeps the pane's page size too.
        if let paneMotionHold { (tab.contentView as? any BrowserPagePaneMotionHolding)?.holdPage(for: paneMotionHold) }
        pageBars.findBarIfMade?.tab = tab
        addressBar.allowsChromiumSchemes = tab.engineKind == .cef
        extensionToolbar.bind(tab)
        toolbarButtons.bind(tab)
        addressBar.bindKeywords(of: tab)
        addressBar.bindPreloading(of: tab)
        findBarGeneration += 1; findBarPresented = false; findBarFadingOut = false
        if let findBar = pageBars.findBarIfMade, !findBar.isHidden { old?.clearFind(); findBar.isHidden = true }
        siteChrome.withInitialAttach { observation = ObservationLoop { [weak self] in self?.render() } }
        promptObservation = ObservationLoop { [weak self] in
            self?.renderPrompt()
            self?.updateOcclusion()
        }
        linkStatusObservation = ObservationLoop { [weak self] in self?.renderLinkStatus() }
        bindProgressLine()
    }

    /// The load progress line follows `tab` (`ProgressLineView.bind`): on attach, and when the same tab comes back
    /// from a wait for a new tab.
    func bindProgressLine() {
        progressLine.bind(tab: tab, design: design) { [weak self] in self?.isAwaitingTab ?? true }
    }

    /// Permission prompts in the bar; JavaScript dialogs as cmux dialogs on this tab.
    /// A verification code offer shows under its code field instead (`VerificationSuggestionController`).
    func renderPrompt() {
        let first = tab.pendingPrompts.first
        let suggested: Bool
        if case .verificationOffer = first?.kind { suggested = verificationSuggestions.render(first) } else {
            suggested = verificationSuggestionsIfMade?.render(nil) ?? false
        }
        promptDialogs.render(suggested ? nil : first, in: contentContainer, shownBar: pageBars.promptBarIfMade) { [pageBars] in pageBars.promptBar }
    }

    func render() {
        // The tab's state is read before the wait check, so the render loop stays armed through a wait for a new tab.
        let state = tab.state; guard !isAwaitingTab else { return }
        backButton.isEnabled = state.canGoBack; forwardButton.isEnabled = state.canGoForward
        reloadButton.isEnabled = !hosted.rowField.isNewTabRow

        let loading = state.showsLoad
        if loading != showsStop {
            showsStop = loading
            reloadButton.setIcon(loading ? .browserToolbarStop : .browserToolbarReload, label: loading ? Strings.stop : Strings.reload)
        }
        let shown = updateAddress(for: state)
        BrowserWakingAddress.syncTrailingControls(on: self, shown: shown)

        pageStatus.render(state)

        setToolbarHidden(wantsToolbarHidden)
        siteChrome.sync(animated: !siteChrome.isAttaching)
        updateOcclusion()
        if state.isContentFullscreen != reportedContentFullscreen {
            reportedContentFullscreen = state.isContentFullscreen
            // task-owner: the host's window work runs after this render, outside its observation.
            Task { @MainActor [weak self, on = reportedContentFullscreen] in self?.onContentFullscreenChange?(on) }
        }
    }

    /// A move to a screen with another scale snaps the toolbar gap again.
    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // Every scale-snapped value, not only the row height: the omnibar's top was computed
        // before the view had a window, at the main screen's scale (1 pt off on a 1x display).
        density.reapply()
    }

    public override func layout() {
        print("PROBE layout in \(frame.size) super \(superview?.bounds.size ?? CGSize(width: -1, height: -1)) \(type(of: superview)) before tb \(toolbar.frame) area \(contentContainer.frame) :: " + Thread.callStackSymbols.dropFirst(1).prefix(16).map { String($0.dropFirst(4).prefix(150)).split(separator: " ").dropFirst(2).prefix(3).joined(separator: " ") }.joined(separator: " < "))
        defer { print("PROBE layout out tb \(toolbar.frame) area \(contentContainer.frame)") }
        PageOffscreenParking.noteChromeLayout(of: self) // a parked New Tab spare's row laid out: counted where it waits
        applyToolbarLayout()
        super.layout()
        // Auto Layout may defer a subtree's frames: the address bar's (the card follows it after this pass), and a
        // page bar's glass two levels down on its first show (its hole in the page would be empty).
        for view in [addressBar as NSView] + pageBars.shown.map(\.bar) { view.layoutSubtreeIfNeeded() }
        addressBar.followLayout(); hosted.rowField.report()
        updateOcclusion()
        fitLinkStatus()
        syncPageOverlays()
    }

    /// Child-window pages draw above this view; tell them where the find
    /// bar, prompt bar, and error page cover them (floating cards are on
    /// the overlay host instead, `PageFloatingOverlays`).
    ///
    /// The find and prompt bars are rounded glass: a page that takes rounded
    /// holes (`BrowserRoundedOcclusionHosting`) gets each bar's glass with its
    /// corner radius, so the page shows around the corners instead of a square
    /// of pane ground (Lawrence 2026-10-27, the save-password bar).
    private func updateOcclusion() {
        guard let occluded = tab as? any BrowserOcclusionHosting else { return }
        let bars = pageBars.shown
        var squares = pageStatus.shown
        if let rounded = occluded as? any BrowserRoundedOcclusionHosting {
            let holes = bars.map { bar, glass in
                glass.map { CEFClipShape.RoundedRect(rect: $0.convert($0.bounds, to: tab.contentView), radius: $0.cornerRadius) }
                    ?? CEFClipShape.RoundedRect(rect: convert(bar.frame, to: tab.contentView), radius: 0)
            }
            if rounded.roundedOcclusions != holes { rounded.roundedOcclusions = holes }
        } else {
            squares = bars.map(\.bar) + squares
        }
        let rects = squares.map { convert($0.frame, to: tab.contentView) }
        if occluded.occlusionRects != rects { occluded.occlusionRects = rects }
    }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColors() }

    func reparentToolbarScope() { siteChrome.reparent() }
    func syncToolbarChromeTheme(animated: Bool) { siteChrome.sync(animated: animated) }

    /// Surface token in an opaque window, clear over a see-through one (windows.md);
    /// the toolbar takes the live website header color on Shell, else `appearance.surfaces.browserChrome` (R55).
    func updateColors() { siteChrome.applyToolbarSurfaces(animated: false) }
}

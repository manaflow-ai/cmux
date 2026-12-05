import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextBridge
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextBrowserHost
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextWakeups
import Observation
import os

/// One layout leaf: the pane's tab strip on top (or at the bottom,
/// `tabs.barPosition`, R109) and the selected tab's content beside it.
/// Manual frame layout; heights come from live design tokens.
/// The strip is the pane's header, or with the strip at the bottom its
/// footer: the layout's border and rounded corners trace the content host
/// between them, a browser's toolbar included.
final class PaneContentView: NSView, PaneContentChrome, PaneMotionHolding, AgentRenderHome, PaneTabRowFieldPane {
    let stripView: TabStripView
    /// The strip's colors: its pane's scope, subtler while another pane has focus (`setChromeEmphasis`). Chrome, not
    /// `.terminal`, which keeps the terminal theme under an App Theme (`PaneStripAppThemeTests`).
    private let stripScope = ThemeScope(level: .workspace)
    /// The pane's own scope, under its workspace's: it pins nothing unless the pane has its own
    /// background (`PaneContentView+Backdrop`), so its strip and content inherit as before.
    let paneScope = ThemeScope(level: .workspace)
    /// The pane's own background and tint (`PaneContentView+Backdrop`).
    let backdropState = PaneBackdropState()
    var wallpaperBadge: AccountWallpaperBadge? // shows the signed-in account on its own art view's badge (`AppServices.wallpaperBadge`)
    private var paneBackgroundsObservation: Task<Void, Never>?
    let contentHost = PaneContentAreaView()
    private(set) weak var content: NSView?
    /// Explicitly observed ownership: first-paint holds can change this without a tab-store update.
    let nativeToolOwner = PaneNativeToolOwner()
    /// A view in the window that this pane, in no window yet, shows: it moves here when the pane enters one.
    private var windowEntry = WindowEntryHandoff()
    private var tokenObservation: Task<Void, Never>?
    /// The pane's size changed (divider drag, window resize, animation).
    var onResize: (() -> Void)?
    var onPaneHeaderHeightChange: (() -> Void)?
    private var contentCornerRadius: CGFloat = 0
    /// The edge the strip sits on (`tabs.barPosition`, R109); follows
    /// `DesignSettings` (`observePlacement`).
    var barPosition: TabBarPosition = .top {
        didSet { if barPosition != oldValue { updateBand() } }
    }
    private var placementObservation: Task<Void, Never>?
    /// The pane's buttons at the strip's trailing end (`PaneContentView+Toolbar`).
    var toolbar: PaneToolbar? { didSet { installToolbar(replacing: oldValue) } }
    /// Its tab bar's empty space drags the pane onto another to swap them (cx-8bv1j).
    var swapDrag: PaneSwapDrag?
    /// The acting agent's name tag (`PaneContentView+AgentTag`).
    let agentTag = AgentPresenceTagView()
    var terminalHistoryButton: TerminalHistoryButton?
    /// A zoomed pane's Exit Zoom button at the content's top-right (`PaneContentView+AgentTag`), made at its first zoom.
    var zoomIndicator: PaneZoomIndicatorView?
    private var agentTagObservation: Task<Void, Never>?
    /// No strip: the person hid this pane's tab bar (``PaneTabBar``).
    var hidesStrip = false {
        didSet {
            guard hidesStrip != oldValue else { return }
            // Applied in layout(): a paint hold may keep the strip until its swap.
            refreshBandHeight()
            needsLayout = true
        }
    }
    /// Vertical tabs (`PaneContentView+VerticalTabs`): the pane's tabs as a list on its leading edge
    /// instead of the strip; nil shows the strip.
    var verticalTabs: PaneVerticalTabs? {
        didSet { if verticalTabs != oldValue { applyVerticalTabs() } }
    }
    /// The vertical list, made the first time the pane shows vertical tabs.
    var verticalList: VerticalTabListView?
    /// A browser's tab bar above or below its toolbar (`tabs.barOrder`, R109).
    var barOrder: TabBarOrder = .aboveToolbar {
        didSet { if barOrder != oldValue { updateBand() } }
    }
    /// The edge a browser's or page's omnibar row sits on (`browser.toolbarPosition`); the
    /// pane hands it to what it shows. Follows `DesignSettings` (`observePlacement`).
    var toolbarPosition: ToolbarPosition = .top {
        didSet {
            guard toolbarPosition != oldValue else { return }
            // Pinned to the same browser, the pins and VoiceOver order are made again for the new edge.
            releaseBand()
            applyToolbarPosition()
            updateBand()
        }
    }
    /// The browser whose header band the strip uses (`PaneContentView+Band`).
    weak var bandHost: (any PaneHeaderBandHosting)?
    /// The strip's constraints to that band; empty while it is not pinned.
    var bandPins: [NSLayoutConstraint] = []
    /// Whether the strip is pinned to a browser's header band.
    var isBandActive: Bool { !bandPins.isEmpty }
    private var reportedChrome: (header: CGFloat, footer: CGFloat, leading: CGFloat, framed: Bool) = (-1, -1, -1, true)
    /// The outgoing view kept while the shown one has not painted (`PaneContentView+PaintHold`).
    let paintHold = PanePaintHold(owner: "pane.paint-hold"), stripHold = PaneStripHold(owner: "pane.strip-hold")
    /// The strip the hold's outgoing view showed under, kept until the swap.
    var holdKeepsStrip = false
    /// An agent page's last image under the content at launch (`PaneContentView+LaunchImage`).
    var launchImageView: NSView?
    var launchImageSizes: [CGSize] = [] // its pixels fit: the host's size when shown, and the image's own
    /// Move covers clear without invoking their one-frame reveal callback on resize.
    var launchImageInvokesResizeCallback = true
    /// Runs once when the launch image goes (`clearLaunchImage`).
    var onLaunchImageCleared: (() -> Void)?
    /// Asked when the launch image's limit is up, before it goes: `false` keeps the frame, because
    /// the page it stands in for is still coming and dropping it now would leave the pane empty
    /// (`PaneContentView+LaunchImage`). Nil means the limit clears it, as it does for a frame held
    /// over a page that has already painted.
    var launchImageMayClear: (() -> Bool)?
    let launchImageDeadline = DemandTimer(owner: "pane.launch-image")
    let launchReveal: LaunchReveal // holds `contentHost` clear; a launch image releases it
    /// Browsers this pane showed before, kept in place and hidden, oldest
    /// first (`PaneContentView+Parking`).
    var parked: [ParkedContent] = []
    var keepsClosedPage: ((NSView) -> Bool)? // asked before a closed tab's page leaves the window; true: `NewTabSparePool.keepInWindow` moved it
    let browserChrome = BrowserPaneChrome(), rowField = PaneTabRowFieldRow() // the pane's browser tabs' one chrome; the shown view's address field in the tab row (`OmnibarPlacement`)

    /// - Parameter reveal: Holds the strip until the first tabs arrive and
    ///   the content until the first terminal frame (launch load-in).
    init(stripModel: TabStripModel, reveal: LaunchReveal = .shared) {
        stripView = TabStripView(model: stripModel)
        launchReveal = reveal
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        barPosition = DesignSettings.shared.tabBarPosition
        barOrder = DesignSettings.shared.tabBarOrder
        toolbarPosition = DesignSettings.shared.browserToolbarPosition
        wantsLayer = true
        addSubview(contentHost)
        addSubview(stripView)
        paneScope.root(self)
        stripScope.root(stripView)
        reveal.hold(stripView, until: .tabs)
        reveal.hold(contentHost, until: .pane)
        agentTagObservation = observeAgentTag(stripModel)
        themeDidChange()
        tokenObservation = Task { [weak self] in
            for await _ in ObservationStream({ (PaneChromeMetrics.current, ChromeTunables.nativeRowTools.value, stripModel.hidesLoneTab, OmnibarPlacement.current) }) {
                self?.needsLayout = true
                self?.refreshBandHeight()
            }
        }
        paneBackgroundsObservation = Task { [weak self] in
            for await _ in ObservationStream({ (DesignSettings.shared.paneBackgrounds, DesignSettings.shared.flourishes.paneArt) }) { self?.paintPaneBackdrop() }
        }
        placementObservation = Task { [weak self] in
            for await (position, order, toolbar) in ObservationStream({
                (DesignSettings.shared.tabBarPosition, DesignSettings.shared.tabBarOrder, DesignSettings.shared.browserToolbarPosition)
            }) {
                self?.barPosition = position
                self?.barOrder = order
                self?.toolbarPosition = toolbar
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            tokenObservation?.cancel()
            placementObservation?.cancel()
            paneBackgroundsObservation?.cancel()
            agentTagObservation?.cancel()
        }
    }

    nonisolated override var isFlipped: Bool { true }

    override func layout() {
        let liveStart = ResizeStepTimes.startIfLive(window?.inLiveResize) // a resize step's phase: this pane's layout by its content
        defer { ResizeStepTimes.recordLive(ResizeStepTimes.typePhase("pane_content", content), since: liveStart) }
        let stripHeight = self.stripHeight, placedFor = visibleContent
        let contentHeight = max(0, bounds.height - stripHeight), onTop = barPosition == .top
        // Pinned to a browser's band, the strip follows its constraints and
        // the browser fills the pane (its band holds the strip's place).
        let shown = shownStripHeight
        toolbar?.view.isHidden = shown <= 0
        let shownTools = toolbarWidth(shown: shown, sharing: true), room = bounds.width - shownTools, held = content.map { contentHost.placesInHold($0) } ?? false, row = content.map { contentHost.keepsOutOfTabRowInHold($0) } ?? false ? nil : tabRowSharer // held: a key hold's area places a terminal's host or a browser's chrome (and the Home, which keeps its size: the row stays the strip's); any other content lays out here in each frame
        let rowContent = row?.fitsTabRow(room: room) == true ? row : nil, rowTools = rowContent?.tabRowWidth(room: room) ?? 0, rowNeed = rowContent?.tabRowNeedWidth(room: room) ?? 0, tools = toolbarWidth(shown: shown, sharing: rowTools > 0)
        // The strip shows at every tab count (#34327); a chat alone in its pane hides its tab only with tabs.hideLoneChatTab on.
        stripView.isHidden = shown <= 0 || rowTools > 0 && rowContent?.tabRowTakesLoneTab == true && stripView.model.hidesLoneTab
        let (slot, accessoryRoom) = TabRowAccessoryFit.fit(base: TabRowSlotFit.base(kept: shown <= 0 ? 0 : toolbar?.view.stripSlot(tools + rowNeed, in: bounds.width, of: stripView.model, recording: !held && hostsContent && paintHold.kept == nil && !(rowContent is LaunchImageTabRowStandIn), sharer: onTop && !isBandActive ? content as? PaneTabRowSharing : nil) ?? tools + rowNeed, own: shownTools + rowNeed, width: bounds.width, tabs: stripView.isHidden ? 0 : stripView.naturalWidth), // crowded tabs take back room kept for other tabs' buttons and for pins that do not show (TabRowSlotFit)
                                                           accessory: rowTools - rowNeed, width: bounds.width, tabs: stripView.isHidden ? 0 : stripView.naturalWidth) // the summary: only what the tabs leave at full width (#53314)
        if !isBandActive { // the strip, beside the shown view's address field when that sits in the tab row (`OmnibarPlacement`)
            rowField.place(stripView, in: NSRect(x: 0, y: onTop ? 0 : bounds.height - shown, width: bounds.width - slot, height: shown), pane: self, content: onTop && shown > 0 && !stripView.isHidden && verticalTabs == nil && barOrder == .aboveToolbar && hostsContent ? content : nil, field: BrowserTabRowField.host(of: content as? BrowserChromeView ?? AgentPaneView.omnibarRow(of: content)), keeps: placedFor !== content, keptField: BrowserTabRowField.host(of: placedFor as? BrowserChromeView ?? AgentPaneView.omnibarRow(of: placedFor)), tabs: (stripView.tabTop, stripView.metrics.endGap(scale: window?.backingScaleFactor ?? 2)), tools: shownTools)
            toolbar?.view.frame = TabRowSlotFit.toolbarFrame(width: bounds.width, minY: stripView.frame.minY, height: shown, slot: slot, tools: tools, shown: shownTools, rowNeed: rowNeed)
        } else { rowField.withdraw() }
        // A toolbar row under the strip (a browser's omnibar) or content sharing the tab row (the docked Home, msg 31502): no divider.
        stripView.meetsToolbar = onTop && !isBandActive && shown > 0 && (rowTools > 0 || (visibleContent as? any ToolbarEdgeHosting)?.showsToolbarRowAtTop == true)
        (visibleContent as? any ToolbarEdgeHosting)?.meetsTabStrip = onTop && !isBandActive && shown > 0 && (visibleContent as? any ToolbarEdgeHosting)?.showsToolbarRowAtTop == true
        var hostFrame = isBandActive || rowTools > 0 || rowField.liesUnderRow ? bounds : NSRect(x: 0, y: onTop ? stripHeight : 0, width: bounds.width, height: contentHeight)
        contentHost.paintsRestingGround = rowTools <= 0
        let listWidth = layoutVerticalList()
        if listWidth > 0 { (hostFrame.origin.x, hostFrame.size.width) = (hostFrame.minX + listWidth, max(0, hostFrame.width - listWidth)) }
        let hostChanged = contentHost.frame != hostFrame
        if hostChanged { contentHost.frame = hostFrame; paintHold.placeKept() } // a kept outgoing view stays where it shows until the swap
        reportHeaderIfChanged() // after the host's frame: its leading edge is the list's width
        if launchImageView != nil, !held, let shown = launchImageSizes.first, shown != .zero, !launchImageSizes.contains(where: { abs($0.width - contentHost.bounds.width) <= 2 && abs($0.height - contentHost.bounds.height) <= 2 }) {
            // A move cover owns the clear callback that reveals the page on its next frame. A resize drops old-size pixels, but
            // not a grow to the image's own size (±2 pt of pixel rounding): a restored chat's tools joining the tab row (Leo 10-24).
            clearLaunchImage(invokeCallback: launchImageInvokesResizeCallback)
            launchImageInvokesResizeCallback = true
        }
        // Lay out the browser's band after the host frame its constraints depend on.
        super.layout()
        toolbar?.view.refreshCorner() // the controls' hover spans the strip's frame, set above or by the band's constraints
        // Restored terminal views are attached while the pane is still at
        // zero size. Reapply their frame after the host receives its launch
        // bounds so Ghostty and its find/glass overlays get a real first
        // layout pass instead of staying at width zero.
        if hostsContent, !held, let content {
            let resized = content.frame != contentHost.bounds
            if resized { content.frame = contentHost.bounds }
            // Content shown before the pane had its size (a restored selected
            // tab) was laid out at that size. A browser chrome lays out its
            // toolbar and page area by constraints from its own bounds: left
            // to AppKit's follow-up pass it can keep the stale frames (page
            // area 0 high at the bottom, toolbar under it) until a tab switch.
            // Lay it out at its new size now, in this pass (a descendant).
            if hostChanged || resized {
                content.needsLayout = true
                content.layoutSubtreeIfNeeded()
            }
        }
        // A chat shown at the frame it was parked at (`install`) follows the host again.
        if !held, hostsContent, let content, content.autoresizingMask.isEmpty, content is PaneParkableContent {
            content.autoresizingMask = [.width, .height]
        }
        if !contentHost.isHolding { layoutParked() }
        layoutAgentTag()
        if !held, hostsContent, let sharing = content as? PaneTabRowSharing { sharing.offerTabRow(height: rowContent == nil ? 0 : shown, trailingInset: toolbarWidth(shown: shown, sharing: true), tabs: !stripView.isHidden, toolbar: toolbar?.view, accessoryRoom: accessoryRoom, in: self) } else if !held { toolbar?.view.paintTabRowHole(nil) }
        if contentHost.takeEndedHold() || hostChanged && !contentHost.isHolding { onResize?() }
        if visibleContent !== placedFor, OmnibarPlacement.current != .separate { layout() } // a hold ended in this layout (a page laid out above answered from its own `layout()`): the tab row was placed for the view it kept, and AppKit runs no layout asked for from inside this one
    }

    // MARK: PaneContentChrome

    private var visibleContent: NSView? {
        paintHold.kept.flatMap { $0.superview === contentHost ? $0 : nil } ?? (hostsContent ? content : nil)
    }

    /// The selected agent page, for native controls owned by the page: the incoming one while a
    /// paint hold still shows the outgoing view.
    var displayedAgentPaneView: AgentPaneView? { hostsContent ? content as? AgentPaneView : nil }

    /// The controls and their callback follow the selected page, including an outgoing first-paint hold.
    func refreshNativeToolOwner() {
        if let agent = content as? AgentPaneView, !hostsContent, agent.superview == nil {
            // Reparenting invokes this refresh on the old pane before the new pane binds its callback.
            agent.onNativeToolOwnerChange = nil
            agent.onNativeToolMenuRequested = nil
        }
        nativeToolOwner.model = displayedAgentPaneView?.model
        toolbar?.refresh()
    }

    var paneFramesContent: Bool { !(visibleContent is AgentPaneView) }

    /// The hosted content's own header, if it reports one (a browser's
    /// toolbar does not: it is inside the content area).
    private var innerChrome: PaneContentChrome? { visibleContent as? PaneContentChrome }

    /// A chat with its native tab strip hidden still owns the top strip in its
    /// webview. Keep the pane ring below that strip so focus does not draw an
    /// extra hairline above the chat header (Austin, 2026-10-23).
    private var hiddenAgentHeaderHeight: CGFloat {
        guard hidesStrip, visibleContent is AgentPaneView else { return 0 }
        return PaneChromeMetrics.current.resolvedStripHeight(scale: window?.backingScaleFactor ?? 2)
    }

    var paneHeaderHeight: CGFloat {
        if hiddenAgentHeaderHeight > 0 { return hiddenAgentHeaderHeight }
        // The band is inside the browser, under its toolbar.
        return (barPosition == .top && !isBandActive ? shownStripHeight : 0) + (innerChrome?.paneHeaderHeight ?? 0)
    }

    /// The strip below the content (`tabs.barPosition` bottom); else 0. In a browser's band
    /// (between its page and a bottom toolbar) it is inside the content area.
    var paneFooterHeight: CGFloat { barPosition == .bottom && !isBandActive ? shownStripHeight : 0 }

    /// The strip's height: its tabs sit with equal gaps above (from the
    /// pane cell's top, through the pane padding) and below (to the content
    /// border), on this window's pixel grid (`PaneChromeMetrics`).
    var stripHeight: CGFloat {
        hidesStrip ? 0 : PaneChromeMetrics.current.resolvedStripHeight(scale: window?.backingScaleFactor ?? 2)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshBandHeight()
        needsLayout = true
    }

    func setPaneContentCornerRadius(_ radius: CGFloat) {
        contentCornerRadius = radius
        applyCornerRadius()
    }

    /// The content host is the pane's one rounded container, for every kind
    /// of content: a browser's toolbar sits inside it, as a terminal does.
    private func applyCornerRadius() { contentHost.setCornerRadius(paneFramesContent ? contentCornerRadius : 0) }

    var paneMotionHoldArea: PaneContentAreaView? { contentHost.holdArea(for: content, drawsInTabRow: tabRowSharer?.drawsInTabRow(room: bounds.width - toolbarWidth(shown: shownStripHeight, sharing: true)) == true) } // a key resize holds nothing of the pane, a band browser and a tab-row chat too: the area tells the hold to the producers in it; the stated exception (the Home, `PaneKeyResizeHeld`) is the area's to decide
    /// The page shown now that may share the tab row: in the content area, under a strip on top, not in a browser's band.
    private var tabRowSharer: PaneTabRowSharing? { barPosition == .top && !isBandActive && !hidesStrip && shownStripHeight > 0 ? (hostsContent ? content as? PaneTabRowSharing : nil) ?? (launchImageView == nil ? nil : LaunchImageTabRowStandIn().sharer(paneSize: bounds.size, imageSize: launchImageSizes.last)) : nil } // a restored chat's whole-pane last frame lays the row out as its view will (`LaunchImageTabRowStandIn`)

    func paneFrameInWindowDidChange() {
        stripView.updateWindowControlsAvoidance()
        // Content with no strip of its own over it (Home's header) keeps clear of the traffic lights too.
        WindowControlsAvoiders.refresh(in: window)
        // The pane moved under a possibly still pointer (column scroll, split resize).
        stripView.paneMovedInWindow()
    }

    private func reportHeaderIfChanged() {
        let chrome = (header: paneHeaderHeight, footer: paneFooterHeight, leading: contentHost.frame.minX, framed: paneFramesContent)
        guard chrome != reportedChrome else { return }
        reportedChrome = chrome
        onPaneHeaderHeightChange?()
    }

    /// A first-paint hold ended: framing follows the view that became visible in this transaction.
    func refreshContentFrame() {
        applyCornerRadius()
        reportHeaderIfChanged()
    }

    /// Swaps the hosted content view. Returns the previous one. Focus is
    /// not handled here: the window's `FocusCoordinator` re-targets the
    /// keyboard when the pane reports the new content.
    @discardableResult
    func show(_ view: NSView?) -> NSView? {
        let previous = content
        guard previous !== view || (view != nil && !hostsContent && !(view?.staysParked(awayFrom: self) ?? false)) else { return previous }
        Self.tabSwitchMark("show")
        defer { Self.tabSwitchMark("shown") }
        // Another pane may have reparented `previous` already (a moved tab):
        // only a view still installed here is removed.
        let hosted = previous.flatMap { $0.superview === contentHost ? $0 : nil }
        // An agent page draws nothing until it paints: what this pane showed stays until then
        // (`beginPaintHold`), not an empty pane. Not a browser whose header band the strip leaves
        // now (its header would jump while it stays). While an earlier switch waits, what shows is the content it keeps.
        let kept = paintHold.kept.flatMap { $0.superview === contentHost ? $0 : nil }
        let shown = kept ?? hosted, overPicture = launchImageView?.superview === contentHost && (view as? AgentPaneView).map { $0.model.newTab != nil && !$0.model.hasPainted } == true && launchImageSizes.last == AgentPaneNewTabFrame.pageArea(of: contentHost, in: self, strip: stripHeight, stripOnTop: barPosition == .top).size // a New Tab page that never painted, over the pane's picture of it (`AgentTabContent.drawLastPage`) at the page's own size: the picture shows now, no hold of the tab before
        let holds = !isBandActive && !overPicture && PanePaintHold.holds(view, replacing: shown)
        // The strip's band pins end before the browser leaves (R109).
        if hosted !== view { releaseBand() }
        if holds, kept != nil {
            // The page that never showed leaves; what shows stays for this hold.
            paintHold.handOff { [weak self] page in self?.retire(page) }
        } else {
            // An earlier switch still waiting on a first frame ends now.
            endPaintHold()
        }
        var leaving = hosted !== view && !holds ? hosted : nil
        // Its omnibar row on this pane's edge before it lays out here.
        (view as? any ToolbarEdgeHosting)?.toolbarPosition = toolbarPosition
        contentHost.easesGround(TabSwitchMorph.isOn) { if let view, !windowEntry.defers(view, to: contentHost) { install(view, replacing: leaving) } } // TabSwitchMorph
        if holds || (kept == nil && !isBandActive && !overPicture && PanePaintHold.holds(view, replacing: hosted)), let shown, let view { leaving = nil; beginPaintHold(outgoing: shown, incoming: view) } // asked again once in: a chat back from drawn parking learns its move here (`AgentPaneView.movedPageWaits`)
        // A terminal's theme scope inherits this pane's workspace theme.
        view?.reparentRootedThemeScope()
        // Another pane may own `previous` now and have taken its callback.
        if let previous, previous !== view, previous.superview == nil {
            (previous as? PaneContentChrome)?.onPaneHeaderHeightChange = nil
            (previous as? AgentPaneView)?.onNativeToolOwnerChange = nil
            (previous as? AgentPaneView)?.onNativeToolMenuRequested = nil
        }
        if let agent = view as? AgentPaneView {
            let ownerModel = agent.model
            agent.onNativeToolOwnerChange = { [weak self, weak agent] in
                guard let self, let agent, self.content === agent, self.nativeToolOwner.model === ownerModel else { return }
                self.refreshNativeToolOwner()
            }
            agent.onNativeToolMenuRequested = { [weak self, weak agent] id, menuItemID in
                guard let self, let agent, self.content === agent, self.nativeToolOwner.model === ownerModel else { return }
                self.toolbar?.view.presentNativeMenu(toolID: id, menuItemID: menuItemID)
            }
        }
        content = view
        stripHold.follow(view, strip: stripView, first: previous == nil && view is InternalPageView) // a new pane's tab shows with its page
        refreshNativeToolOwner()
        // After the incoming view is in: a browser that leaves stays parked
        // here, and the keyboard it held goes to what shows now.
        if let leaving { retire(leaving) }
        if let inner = innerChrome {
            // A toolbar or bookmarks bar height change only reshapes the
            // pane's rounded area and ring. It arrives from the browser
            // chrome's own layout(): this pane's frames do not depend on it
            // (a pinned strip follows its band constraints), so no layout of
            // this ancestor is requested from inside that pass.
            inner.onPaneHeaderHeightChange = { [weak self] in
                guard let self else { return }
                self.reportHeaderIfChanged()
                // A strip pinned to the browser's band follows the band's
                // guide: one more layout of this pane, asked for after the
                // window's pass, never from inside the browser's layout.
                guard self.isBandActive else { return }
                if let window = self.window as? ShellWindow {
                    window.afterLayoutPass { [weak self] in self?.needsLayout = true }
                } else {
                    self.needsLayout = true
                }
            }
        }
        applyCornerRadius()
        updateBand()
        reportHeaderIfChanged()
        return previous
    }

    /// Lets the content view go without touching it if another pane took it. `parks` (a first
    /// visit, whose surface comes next frame): it stays here, hidden (`retire`), not out of the window.
    /// `keepsClosed` (the pane is tearing down): lets `keepsClosedPage` reparent an untouched New Tab
    /// page into the window's spare parking so closing a split recycles it in-window instead of detaching.
    func detachContent(parks: Bool = false, keepsClosed: Bool = false) {
        // The strip's band pins end before the browser leaves (R109).
        releaseBand()
        // A displaced or closed page cannot reveal this pane's saved frame anymore; a New Tab key's picture goes, and what it cleared draws again.
        AgentPaneNewTabFrame.uncover(contentHost); clearLaunchImage()
        endPaintHold()
        let shown = hostsContent ? content : nil
        (shown as? PaneContentChrome)?.onPaneHeaderHeightChange = nil
        (shown as? AgentPaneView)?.onNativeToolOwnerChange = nil
        (shown as? AgentPaneView)?.onNativeToolMenuRequested = nil
        content = nil
        refreshNativeToolOwner()
        if let shown {
            if parks {
                retire(shown)
            } else if !(keepsClosed && keepsClosedPage?(shown) == true) {
                shown.removeFromSuperview()
            }
        }
        applyCornerRadius()
        updateBand()
        reportHeaderIfChanged()
    }

    /// `content` is installed in this pane (another pane may have taken it).
    var hostsContent: Bool { content?.superview === contentHost }

    func setChromeEmphasis(_ emphasis: ChromeEmphasis, animated: Bool) {
        stripScope.setEmphasis(emphasis, animated: animated)
    }

    /// The strip's scope follows the pane's (a workspace theme).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Cmd-N's panes are built outside the window: the New Tab page moves in now, never out of the window.
        if let view = windowEntry.entered(contentHost), view === content { show(view) }
        // The pins need both views in one window (v4 note 1).
        updateBand()
        reparentRootedThemeScope()
        stripView.reparentRootedThemeScope(); if window != nil { themeDidChange() }
    }

    /// Its parked workspace shows: content an agent drove off screen meanwhile (`AgentRenderWindows`) comes back.
    override func viewDidUnhide() { super.viewDidUnhide(); if let content { takeBack(content) } }
    /// Its window draws again (`AgentRenderHome`) or its render panel was suspended: the tab an agent drove off screen comes back if this pane still shows it.
    func takeBack(_ view: NSView) { if view === content, !hostsContent, view.window == nil || view.window?.identifier == AgentRenderPanel.windowIdentifier { show(view) } }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        reparentRootedThemeScope()
        stripView.reparentRootedThemeScope(); if superview != nil { themeDidChange() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        themeDidChange()
    }
}
// A terminal or page edge inside the titlebar band never moves the window; the strip, hit before this view, answers for its own empty space and the row's.
extension PaneContentView: TitlebarPressDeciding {
    func titlebarPress(atWindowPoint windowPoint: CGPoint) -> TitlebarPress { TabRowSpace(strip: stripView, pane: self).press(atWindowPoint: windowPoint) }
    override func menu(for event: NSEvent) -> NSMenu? { TabRowSpace(strip: stripView, pane: self).menu(for: event) ?? super.menu(for: event) }
}

/// Tab switch timeline marks (cx-asb1): wall-clock ms, so a bench can line
/// them up with the page's own clock. Debug level: nothing is written unless
/// a `log stream --level debug` reads category "tab-switch".
private extension PaneContentView {
    static let tabSwitchLog = Logger(subsystem: "com.cmuxterm.app.next", category: "tab-switch")
    static func tabSwitchMark(_ name: String) { tabSwitchLog.debug("tab-switch \(name, privacy: .public) \(Date().timeIntervalSince1970 * 1_000, format: .fixed(precision: 3), privacy: .public)") }
}

extension PaneSwapDrag {
    /// A pane's drag: a drop runs Swap with Session with the pane under the pointer, the swap's one path (shown in the drop's turn).
    convenience init(pane: PaneController) {
        self.init(strip: pane.view.stripView, pane: pane.layoutPaneID, layout: { [weak pane] in pane?.workspace?.layoutView },
                  dragKey: { [weak pane] in pane?.pane.tabs.first?.id },
                  move: { [weak pane] target in if let pane { TabMoves.movePane(pane, to: target) } },
                  swap: { [weak pane] _, to in
                      guard let pane, let other = pane.workspace?.panes[to] else { return }
                      let swap = ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.paneKey), arguments: ["pane": .target(ActionTargetRef(kind: .pane, id: other.paneKey))])
                      _ = pane.services.registry.perform("palette.swapWithSession", invocation: swap.onMachine(pane.daemon.machineID))
                  })
    }
}

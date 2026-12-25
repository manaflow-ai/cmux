import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextBridge
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextBrowserHost
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextTerminal
import CmuxNextWakeups
import Observation
import os

/// One layout leaf: the pane's tab strip (`tabs.barPosition`, R109) and selected tab's content.
final class PaneContentView: NSView, PaneContentChrome, PaneMotionHolding, AgentRenderHome, PaneTabRowFieldPane, PaneFirstShowPending {
    let stripView: TabStripView
    private let stripScope = ThemeScope(level: .workspace)
    let paneScope = ThemeScope(level: .workspace)
    let backdropState = PaneBackdropState()
    var wallpaperBadge: AccountWallpaperBadge?
    private var paneBackgroundsObservation: OwnedTask?
    let contentHost = PaneContentAreaView()
    private(set) weak var content: NSView?
    let nativeToolOwner = PaneNativeToolOwner()
    var windowEntry = WindowEntryHandoff()
    var explicitBackingScale: CGFloat?
    private var tokenObservation: OwnedTask?
    var onResize: (() -> Void)?, onPaneHeaderHeightChange: (() -> Void)?, projectedContentSize: (() -> CGSize?)?
    private var contentCornerRadius: CGFloat = 0
    var barPosition: TabBarPosition = .top { didSet { if barPosition != oldValue { updateBand(); toolbar?.refresh() } } }
    private var placementObservation: OwnedTask?
    var toolbar: PaneToolbar? { didSet { installToolbar(replacing: oldValue) } }
    var swapDrag: PaneSwapDrag?
    let agentTag = AgentPresenceTagView()
    var terminalHistoryButton: TerminalHistoryButton?
    var zoomIndicator: PaneZoomIndicatorView?
    private var agentTagObservation: OwnedTask?
    var hidesStrip = false { didSet { guard hidesStrip != oldValue else { return }; refreshBandHeight(); needsLayout = true; toolbar?.refresh() } }
    var verticalTabs: PaneVerticalTabs? { didSet { if verticalTabs != oldValue { applyVerticalTabs(); toolbar?.refresh() } } }
    var verticalList: VerticalTabListView?
    var barOrder: TabBarOrder = .aboveToolbar { didSet { if barOrder != oldValue { updateBand() } } }
    var toolbarPosition: ToolbarPosition = .top {
        didSet { guard toolbarPosition != oldValue else { return }; releaseBand(); applyToolbarPosition(); updateBand() }
    }
    weak var bandHost: (any PaneHeaderBandHosting)?
    var bandPins: [NSLayoutConstraint] = []
    var isBandActive: Bool { !bandPins.isEmpty }
    private var reportedChrome: (header: CGFloat, footer: CGFloat, leading: CGFloat, framed: Bool) = (-1, -1, -1, true)
    let paintHold = PanePaintHold(owner: "pane.paint-hold", journal: { InputJournal.shared.append(window: nil, .content(tab: "-", event: $0)) }), stripHold = PaneStripHold(owner: "pane.strip-hold")
    var holdKeepsStrip = false, browserPageStays: ((BrowserChromeView) -> Bool)? // asked before a paint hold keeps a browser's view; true: its tab's page is still on screen under it (its hide is owed, `OwedPageHides`)
    var launchImageView: NSView?
    var launchImageSizes: [CGSize] = [], launchImageInvokesResizeCallback = true
    var onLaunchImageCleared: (() -> Void)?
    var launchImageMayClear: (() -> Bool)?
    let launchImageDeadline = DemandTimer(owner: "pane.launch-image")
    let launchReveal: LaunchReveal
    var parked: [ParkedContent] = []
    var keepsClosedPage: ((NSView, _ paneLeaves: Bool) -> Bool)? // asked before a closed tab's page leaves the window; true: `NewTabSparePool.keepInWindow` has it (it waits here, hidden, for the pool's turn at rest; moved at once when the pane leaves)
    let browserChrome = BrowserPaneChrome(makePageInfoWebContent: AppDelegate.makePageInfoWebContent), rowField = PaneTabRowFieldRow(), ownOmnibars = PaneOwnOmnibarStates() // the pane's browser tabs' one chrome; the shown view's address field in the tab row (`OmnibarPlacement`) and its per-tab state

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
        agentTagObservation = observeAgentTag(stripModel).owned()
        themeDidChange()
        tokenObservation = Task { [weak self] in
            for await _ in ObservationStream({ (PaneChromeMetrics.current, ChromeTunables.nativeRowTools.value, CornerFlush.isShellActive, DesignSettings.shared.chromeStyle, stripModel.hidesLoneTab, OmnibarPlacement.current) }) { self?.needsLayout = true; self?.refreshBandHeight(); self?.toolbar?.refresh() }
        }.owned()
        paneBackgroundsObservation = Task { [weak self] in
            for await _ in ObservationStream({ (DesignSettings.shared.paneBackgrounds, DesignSettings.shared.flourishes.paneArt) }) { self?.paintPaneBackdrop() }
        }.owned()
        placementObservation = Task { [weak self] in
            for await (position, order, toolbar) in ObservationStream({
                (DesignSettings.shared.tabBarPosition, DesignSettings.shared.tabBarOrder, DesignSettings.shared.browserToolbarPosition)
            }) {
                self?.barPosition = position
                self?.barOrder = order
                self?.toolbarPosition = toolbar
            }
        }.owned()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }

    override func layout() {
        let liveStart = ResizeStepTimes.startIfLive(window?.inLiveResize) // a resize step's phase: this pane's layout by its content
        defer { ResizeStepTimes.recordLive(ResizeStepTimes.typePhase("pane_content", content), since: liveStart) }
        let stripHeight = self.stripHeight, placedFor = visibleContent
        let onTop = barPosition == .top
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
            rowField.place(stripView, in: NSRect(x: 0, y: onTop ? 0 : bounds.height - shown, width: bounds.width - slot, height: shown), pane: self, content: onTop && shown > 0 && !stripView.isHidden && verticalTabs == nil && barOrder == .aboveToolbar && hostsContent ? content : nil, field: BrowserTabRowField.host(of: content as? BrowserChromeView ?? AgentPaneView.omnibarRow(of: content)) ?? (content as? InternalPageView)?.tabRowField, keeps: placedFor !== content, keptField: BrowserTabRowField.host(of: placedFor as? BrowserChromeView ?? AgentPaneView.omnibarRow(of: placedFor)) ?? (placedFor as? InternalPageView)?.tabRowField, tabs: (stripView.tabTop, stripView.metrics.endGap(scale: window?.backingScaleFactor ?? 2)), tools: shownTools)
            toolbar?.view.frame = TabRowSlotFit.toolbarFrame(width: bounds.width, minY: stripView.frame.minY, height: shown, slot: slot, tools: tools, shown: shownTools, rowNeed: rowNeed)
        } else { rowField.withdraw() }
        // A toolbar row under the strip (a browser's omnibar) or content sharing the tab row (the docked Home, msg 31502): no divider.
        stripView.meetsToolbar = onTop && !isBandActive && shown > 0 && (rowTools > 0 || (visibleContent as? any ToolbarEdgeHosting)?.showsToolbarRowAtTop == true)
        (visibleContent as? any ToolbarEdgeHosting)?.meetsTabStrip = onTop && !isBandActive && shown > 0 && (visibleContent as? any ToolbarEdgeHosting)?.showsToolbarRowAtTop == true
        let listWidth = layoutVerticalList()
        let hostFrame = PaneTargetGeometry.contentHostRect(
            in: bounds,
            chrome: PaneTargetGeometry.PaneChrome(hidesStrip: hidesStrip, barOnBottom: !onTop, verticalTabWidth: listWidth, fillsPane: isBandActive || rowTools > 0 || rowField.liesUnderRow, stripHeightOverride: stripHeight),
            chromeMetrics: .current, scale: targetBackingScale)
        contentHost.paintsRestingGround = rowTools <= 0 && !rowField.liesUnderRow
        let hostChanged = contentHost.frame != hostFrame
        if hostChanged { contentHost.frame = hostFrame; paintHold.placeKept() } // a kept outgoing view stays where it shows until the swap
        reportHeaderIfChanged() // after the host's frame: its leading edge is the list's width
        if launchImageView != nil, !held, contentHost.bounds.width >= 1, contentHost.bounds.height >= 1, let shown = launchImageSizes.first, shown != .zero, !launchImageSizes.contains(where: { abs($0.width - contentHost.bounds.width) <= 2 && abs($0.height - contentHost.bounds.height) <= 2 }) {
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
        if !held, hostsContent, let sharing = content as? PaneTabRowSharing { sharing.offerTabRow(height: rowContent != nil || (onTop && !isBandActive && !hidesStrip && shown > 0 && verticalTabs == nil && (sharing as? AgentPaneView)?.model.tabRow.nativeToolsEnabled == true) ? shown : 0, trailingInset: toolbarWidth(shown: shown, sharing: true), tabs: !stripView.isHidden, toolbar: toolbar?.view, accessoryRoom: accessoryRoom, in: self) } else if !held { toolbar?.view.paintTabRowHole(nil) }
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

    /// Mirrors the visible browser's website chrome color onto the tab strip for Connected Tab Sheet.
    func syncStripSiteChrome() { stripView.activeTabSiteChromeARGB = (visibleContent as? BrowserChromeView)?.activeSiteChromeARGB }

    var paneFramesContent: Bool { !(visibleContent is AgentPaneView) }

    /// The hosted content's own header, if it reports one (a browser's
    /// toolbar does not: it is inside the content area).
    private var innerChrome: PaneContentChrome? { visibleContent as? PaneContentChrome }

    /// A chat with its native tab strip hidden still owns the top strip in its
    /// webview. Keep the pane ring below that strip so focus does not draw an
    /// extra hairline above the chat header (Austin, 2026-10-23).
    private var hiddenAgentHeaderHeight: CGFloat {
        guard hidesStrip, visibleContent is AgentPaneView else { return 0 }
        return PaneChromeMetrics.current.resolvedStripHeight(scale: targetBackingScale)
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
        hidesStrip ? 0 : PaneChromeMetrics.current.resolvedStripHeight(scale: targetBackingScale)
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
    var tabRowSharer: PaneTabRowSharing? { barPosition == .top && !isBandActive && !hidesStrip && shownStripHeight > 0 ? (hostsContent ? content as? PaneTabRowSharing : nil) ?? (launchImageView == nil ? nil : LaunchImageTabRowStandIn().sharer(paneSize: bounds.size, imageSize: launchImageSizes.last)) : nil } // a restored chat's whole-pane last frame lays the row out as its view will (`LaunchImageTabRowStandIn`)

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
        // now (its header would jump while it stays), nor one whose page was withdrawn (its toolbar over an emptied page): it stays only with its page (`browserPageStays`). While an earlier switch waits, what shows is the content it keeps.
        let kept = paintHold.kept.flatMap { $0.superview === contentHost ? $0 : nil }
        let shown = kept ?? hosted
        if let terminal = view as? TerminalHostView { terminal.prepareTargetForHoldCheck(targetRect: paneTargetHostBounds(for: terminal, in: self), scale: targetBackingScale) }; defer { (view as? TerminalHostView)?.clearPendingRevealTarget() }
        let wasBandActive = isBandActive
        let holds = !wasBandActive && (shown as? BrowserChromeView).map({ browserPageStays?($0) == true }) != false && PanePaintHold.holds(view, replacing: shown)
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
        content = view // before `beginPaintHold` so synchronous `whenFirstPainted` sees `outgoing !== content` and retires `outgoing`
        // Lay out a New Tab page synchronously inside the swap transaction so its native omnibar renders on frame 0 (never at 0x0).
        if let agent = view as? AgentPaneView, agent.model.newTab != nil, agent.superview === contentHost, agent.frame.width >= 1, agent.frame.height >= 1 { agent.needsLayout = true; agent.layoutSubtreeIfNeeded() }
        if holds || (kept == nil && !wasBandActive && (hosted as? BrowserChromeView).map({ browserPageStays?($0) == true }) != false && PanePaintHold.holds(view, replacing: hosted)), let shown, let view { leaving = nil; beginPaintHold(outgoing: shown, incoming: view) } // asked again once in: a chat back from drawn parking learns its move here (`AgentPaneView.movedPageWaits`)
        // A terminal's theme scope inherits this pane's workspace theme.
        view?.reparentRootedThemeScope()
        // Another pane may own `previous` now and have taken its callback.
        if let previous, previous !== view, previous.superview == nil {
            (previous as? PaneContentChrome)?.onPaneHeaderHeightChange = nil
            (previous as? AgentPaneView)?.onNativeToolOwnerChange = nil
            (previous as? AgentPaneView)?.onNativeToolMenuRequested = nil
            (previous as? BrowserChromeView)?.onSiteChromeARGBChange = nil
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
        if let chrome = view as? BrowserChromeView {
            chrome.onSiteChromeARGBChange = { [weak self, weak chrome] _ in if let self, let chrome, self.visibleContent === chrome { self.syncStripSiteChrome() } }
        }
        stripHold.follow(view, strip: stripView, first: previous == nil && view is InternalPageView) // a new pane's tab shows with its page
        refreshNativeToolOwner()
        syncStripSiteChrome()
        // After the incoming view is in: a browser that leaves stays parked
        // here, and the keyboard it held goes to what shows now.
        if let leaving { retire(leaving) }; paintHold.retireOrphans(in: contentHost, keeping: content, eligible: { $0 is PaneParkableContent }) { retire($0) }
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
        if view != nil, !firstShown.isEmpty { let waiters = firstShown; firstShown = []; waiters.forEach { $0() } } // its first view: the window's hold counted this pane
        return previous
    }

    /// Lets the content view go without touching it if another pane took it. `parks` (a first
    /// visit, whose surface comes next frame): it stays here, hidden (`retire`), not out of the window.
    /// `keepsClosed` (the pane is tearing down): lets `keepsClosedPage` reparent an untouched New Tab
    /// page into the window's spare parking so closing a split recycles it in-window instead of detaching.
    func detachContent(parks: Bool = false, keepsClosed: Bool = false) {
        // The strip's band pins end before the browser leaves (R109).
        releaseBand()
        // A displaced or closed page cannot reveal this pane's saved frame anymore.
        clearLaunchImage()
        endPaintHold()
        let shown = hostsContent ? content : nil
        (shown as? PaneContentChrome)?.onPaneHeaderHeightChange = nil
        (shown as? AgentPaneView)?.onNativeToolOwnerChange = nil
        (shown as? AgentPaneView)?.onNativeToolMenuRequested = nil
        (shown as? BrowserChromeView)?.onSiteChromeARGBChange = nil
        content = nil
        refreshNativeToolOwner()
        syncStripSiteChrome()
        if let shown {
            if parks { retire(shown) } else {
                NewTabPage.dismissOmnibarEditing(in: shown)
                if !(keepsClosed && keepsClosedPage?(shown, true) == true) { shown.removeFromSuperview() }
            }
        }
        applyCornerRadius(); updateBand()
        reportHeaderIfChanged()
    }

    /// `content` is installed in this pane (another pane may have taken it).
    var hostsContent: Bool { content?.superview === contentHost }
    /// A selected tab and nothing in the content area yet, not even a saved frame shown ahead (`PaneFirstShowPending`): its view is made on a later frame, and the window keeps the workspace it showed until then. `firstShown`: who asked; answered at the end of the show that gives it a view.
    var awaitsFirstShow: Bool { content == nil && stripView.model.selectedID != nil && !contentHost.subviews.contains { !$0.isHidden } }
    var firstShown: [() -> Void] = []; func whenFirstShown(_ body: @escaping () -> Void) { if awaitsFirstShow { firstShown.append(body) } else { body() } }

    func setChromeEmphasis(_ emphasis: ChromeEmphasis, animated: Bool) { stripScope.setEmphasis(emphasis, animated: animated) }

    /// The strip's scope follows the pane's (a workspace theme).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Cmd-N and Cloud panes built outside the window move in here: refresh Chromium visibility after show (earlier refresh read it parked).
        if let view = windowEntry.entered(contentHost), view === content { show(view); refreshChromiumVisibility() }
        // The pins need both views in one window (v4 note 1).
        updateBand(); reparentRootedThemeScope()
        stripView.reparentRootedThemeScope(); if window != nil { themeDidChange() }
    }

    /// Its parked workspace shows or an adopted spare host unhid after `makeContentView`.
    override func viewDidUnhide() { super.viewDidUnhide(); if let content { takeBack(content); if content is AgentPaneView { refreshChromiumVisibility() } } }
    /// Its window draws again (`AgentRenderHome`) or its render panel was suspended: the tab an agent drove off screen comes back if this pane still shows it.
    func takeBack(_ view: NSView) { if view === content, !hostsContent, view.window == nil || view.window?.identifier == AgentRenderPanel.windowIdentifier { show(view) } }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview(); reparentRootedThemeScope()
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
    override func menu(for event: NSEvent) -> NSMenu? {
        NSMenu.withoutSystemItems(TabRowSpace(strip: stripView, pane: self).menu(for: event) ?? super.menu(for: event))
    }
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
                  emptyDock: { [weak pane] point in
                      guard let pane, let window = pane.view.window?.delegate as? WindowController,
                            let target = window.emptyDockTarget(atScreen: point) else { return nil }
                      let id = target.workspaceID, services = pane.services
                      guard let source = pane.workspace?.workspace.id, source != id,
                            services.machines.daemon(forWorkspace: id) === pane.daemon,
                            !services.windows.crossesIncognito(from: source, to: id) else { return (target.page, nil) }
                      return (target.page, { _ = TabMoves.pane(pane.pane, toWorkspace: id, services: services) })
                  },
                  swap: { [weak pane] _, to in
                      guard let pane, let other = pane.workspace?.panes[to] else { return }
                      let swap = ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.paneKey), arguments: ["pane": .target(ActionTargetRef(kind: .pane, id: other.paneKey))])
                      _ = pane.services.registry.perform("palette.swapWithSession", invocation: swap.onMachine(pane.daemon.machineID))
                  })
    }
}

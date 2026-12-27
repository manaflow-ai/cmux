import AppKit
public import CmuxNextAgentPane
import CmuxNextBrowser
public import CmuxNextDesign
import CmuxNextLayout
import CmuxNextRemoteLayerPane
import CmuxNextTerminal

/// Content a pane keeps in place, hidden, while another tab shows (browser perf phase 2, cx-asb1; terminals,
/// perf-tabs I6; helper panes). Taking a browser's chrome out of the window and back costs AppKit tens of ms on each
/// tab switch (its constraints and controls leave and join the window's layout engine, and a Chromium page re-adds its
/// child window). A hidden view stops drawing, takes no events and is not in the accessibility tree; the content
/// lifecycle (`TabContentCache.conceal`) stops the page or surface rendering.
@MainActor
protocol PaneParkableContent: NSView {}

extension BrowserChromeView: PaneParkableContent, PaneCommitMotionPicture {} // a page's picture: its pane rides a move, its host holds it
extension TerminalHostView: PaneParkableContent {}
/// An agent page (a chat or New Tab page) too: putting a WKWebView back into a window waits
/// synchronously for its web process (170-215 ms on Cmd-W back to a New Tab page, #20516).
extension AgentPaneView: PaneParkableContent, PaneTabRowSharing, PaneCommitMotionPicture {} // a page's picture too
/// An internal page (Markdown, a file viewer, Settings) is a WKWebView too: taking it out of the window
/// and back on every switch re-attached its web process the same way (tab-switch-fast). Its view
/// lives as long as its tab (`InternalPageTabStore.close` removes it), so parking costs no memory. Its
/// page's tools share the tab row (the docked Home's Chief tools, `HomeDockSwitchView+TabRow`). Each internal page is a page's picture too, Home with them: its pane rides a move, and its host holds it.
extension InternalPageView: PaneParkableContent, PaneTabRowForwarding, PaneCommitMotionPicture { var tabRowSharer: PaneTabRowSharing? { content as? PaneTabRowSharing } }
/// Its page's rows in the pane's more menu (the docked Home's Chief Actions, `ChiefPaneTools`).
extension InternalPageView: PaneMoreMenuContributing {
    func paneMoreMenuItems() -> [NSMenuItem] { (content as? PaneMoreMenuContributing)?.paneMoreMenuItems() ?? [] }
}

extension RemoteLayerPaneView: PaneParkableContent {} // hidden, its frame nudge steps nothing (2026-12-21)
/// One parked view, weak: the content cache owns it.
struct ParkedContent {
    weak var view: NSView?
}

/// What bounds the parked set is not a count: every parked view is the live content of a tab in this
/// pane (`PaneController.dropClosedParked` drops a closed, moved or replaced one on each strip update),
/// and what it costs is held by its owner anyway: an evicted terminal leaves the window with its surface
/// (`TabContentCache.evict`), a hibernated page keeps only its picture. A count cap (8) made a pane with
/// more tabs than that pay a window move on every switch of a cycle: held Ctrl-Tab over 10 or 30 tabs
/// evicted each view 8 switches before its turn came back (pane-tab-switch-fast).
extension PaneContentView {

    /// Puts `view` on screen as the pane's content: unhides if parked here, else adds it.
    func install(_ view: NSView, replacing leaving: NSView? = nil) {
        if AgentPageDrawnParking.install(content: view, in: contentHost, at: parkedFrame(of: view) ?? contentHost.contentBounds(for: view), fills: parkedFrame(of: view) == nil, cover: self) { needsLayout = true; return refreshNativeToolOwner() }
        guard view.superview === contentHost else {
            let target = paneTargetHostBounds(for: view, in: self)
            (view as? any RevealPreparable)?.prepareForReveal(targetRect: target, scale: targetBackingScale)
            if view.frame != target { view.frame = target }
            if target != contentHost.bounds { view.autoresizingMask = []; needsLayout = true } else { view.autoresizingMask = [.width, .height] }
            contentHost.addSubview(view); refreshNativeToolOwner()
            if view is PaneParkableContent { view.isHidden = false }
            return
        }
        parked.removeAll { $0.view == nil || $0.view === view }
        let target: NSRect
        if let frame = parkedFrame(of: view), frame != contentHost.bounds || contentHost.keepsOutOfTabRowInHold(view), view.frame == frame || contentHost.isHolding {
            target = frame; view.autoresizingMask = []; needsLayout = true
        } else {
            target = paneTargetHostBounds(for: view, in: self)
            if target != contentHost.bounds { view.autoresizingMask = []; needsLayout = true } else { view.autoresizingMask = [.width, .height] }
        }
        (view as? any RevealPreparable)?.prepareForReveal(targetRect: target, scale: targetBackingScale)
        if view.frame != target { view.frame = target }
        let subviews = contentHost.subviews
        if let mine = subviews.firstIndex(of: view), let above = subviews.lastIndex(where: { !$0.isHidden && $0 !== view && $0 !== leaving }), above > mine {
            contentHost.addSubview(view, positioned: .above, relativeTo: subviews[above])
        }
        if view is PaneParkableContent { view.isHidden = false }
    }

    /// The pane stops showing `view`: a terminal, browser, agent or internal page stays here, hidden; other
    /// content leaves the pane. A view another pane took is not touched.
    func retire(_ view: NSView) {
        guard view.superview === contentHost else { return }
        (view as? AgentPaneView)?.onNativeToolOwnerChange = nil
        (view as? AgentPaneView)?.onNativeToolMenuRequested = nil
        (view as? BrowserChromeView)?.onSiteChromeARGBChange = nil
        guard view is PaneParkableContent else {
            view.removeFromSuperview()
            refreshNativeToolOwner()
            return
        }
        // The keyboard never stays in a view that does not show: the window
        // takes it, and the focus model re-applies its target (the content
        // shown now), as when a view leaves the window.
        NewTabPage.dismissOmnibarEditing(in: view); view.handKeyboardToWindow()
        (view as? PaneContentChrome)?.onPaneHeaderHeightChange = nil
        if !AgentPageDrawnParking.park(content: view) { view.isHidden = true; AgentPageDrawnParking.cancelHiddenMove(on: view) } // a Chromium chat or internal page waits drawn
        // A hidden agent or internal page stays sized with the pane, so showing it again needs no redraw at a new
        // size (`AgentPageRedraw.awaits`). Terminals and browsers do no work while hidden: `install`
        // sets their frame. A page that shares the tab row is sized by `layoutParked` instead.
        if !(view is AgentPaneView || view is InternalPageView) || parkedFrame(of: view) != nil { view.autoresizingMask = [] }
        parked.removeAll { $0.view == nil || $0.view === view }
        parked.append(ParkedContent(view: view))
        prunePark()
    }

    /// Drops parked views that are gone, moved to another pane, or not
    /// `live` (a closed tab, a replaced view).
    func prunePark(live: ((NSView) -> Bool)? = nil, keeps: ((NSView) -> Bool)? = nil) {
        parked.removeAll { entry in
            guard let view = entry.view else { return true }
            guard view.superview === contentHost else {
                if view.superview == nil {
                    (view as? AgentPaneView)?.onNativeToolOwnerChange = nil
                    (view as? AgentPaneView)?.onNativeToolMenuRequested = nil
                }
                return true
            }
            guard view !== content else { return true }
            guard live?(view) ?? true else {
                (view as? AgentPaneView)?.onNativeToolOwnerChange = nil
                (view as? AgentPaneView)?.onNativeToolMenuRequested = nil
                if keeps?(view) != true { view.removeFromSuperview() } // kept: its owner has it inside the window (moved, or still here and hidden until its turn at rest)
                refreshNativeToolOwner()
                return true
            }
            return false
        }
    }

    /// The frame, in the content host, a parked tab-row-sharing page (a chat) shows at; nil otherwise.
    func parkedFrame(of view: NSView) -> NSRect? {
        guard view is PaneParkableContent, let row = view as? PaneTabRowSharing else { return nil }
        let strip = stripHeight
        let room = bounds.width - (strip > 0 ? toolbar?.view.paneWidthBesideChat(in: bounds.width) ?? 0 : 0)
        let shares = barPosition == .top && !hidesStrip && strip > 0 && row.drawsInTabRow(room: room)
        let chrome = PaneTargetGeometry.PaneChrome(hidesStrip: hidesStrip, barOnBottom: barPosition == .bottom, verticalTabWidth: reservedVerticalTabWidth, fillsPane: shares, stripHeightOverride: strip)
        return contentHost.convert(PaneTargetGeometry.contentHostRect(in: bounds, chrome: chrome, chromeMetrics: .current, scale: targetBackingScale), from: self)
    }

    /// Sizes the hidden pages that share the tab row to the frame they show at (`parkedFrame`), from
    /// `layout()` after the host's frame: a window resize still reaches them, a tab switch does not.
    func layoutParked() {
        for entry in parked {
            guard let view = entry.view, view.superview === contentHost, view !== content, view.isHidden,
                  let frame = parkedFrame(of: view) else { continue }
            view.autoresizingMask = []
            if view.frame != frame { view.frame = frame }
        }
    }

    /// Parked content whose tab closed, moved away or got a new view leaves the window. `liveContent`: the pane's tabs' content
    /// now (every kind: a page tab that parks is never dropped as closed); a browser tab keeps the pane's one browser chrome.
    func dropClosedParked(liveContent: () -> [TabContent]) {
        guard !parked.isEmpty else { return }
        let live = Set(liveContent().map { if case .browser = $0, let chrome = browserChrome.chrome { ObjectIdentifier(chrome) } else { ObjectIdentifier($0.view) } })
        prunePark(live: { live.contains(ObjectIdentifier($0)) }, keeps: keepsClosedPage.map { keep in { keep($0, false) } }) // only a closed tab's page is kept: where it is, hidden, until the pool's turn at rest
    }

    /// Takes every parked view out of the pane (the pane goes away). When `keepsClosed` is true,
    /// untouched New Tab pages stay in the window's spare parking so the pool can recycle them.
    func dropParked(keepsClosed: Bool = false) {
        prunePark(live: { _ in false }, keeps: keepsClosed ? keepsClosedPage.map { keep in { keep($0, true) } } : nil)
        if keepsClosed { for page in contentHost.subviews where page.isHidden && page is AgentPaneView { _ = keepsClosedPage?(page, true) } } // a closed page that waited here for the pool's turn moves with the others
    }
}

extension PaneContentView: RevealPendingHosting, RevealPreparable {
    var pendingRevealView: NSView? { windowEntry.pendingView }
    var expectedContentSizeForReveal: CGSize? { paneExpectedRevealContentSize(self) }
    func prepareForReveal(targetRect: CGRect, scale: CGFloat) { preparePaneViewForReveal(self, targetRect: targetRect, scale: scale) }
}

private func paneExpectedHostRect(for view: NSView, in pane: PaneContentView) -> CGRect? {
    let fills: Bool? = if pane.toolbarPosition.holdsStripBand(strip: pane.barPosition, order: pane.barOrder), view is any PaneHeaderBandHosting { true }
    else if pane.barPosition == .top, !pane.hidesStrip, pane.shownStripHeight > 0 {
        if !pane.contentHost.keepsOutOfTabRowInHold(view), let s = view as? PaneTabRowSharing, s.drawsInTabRow(room: pane.bounds.width - pane.toolbarWidth(shown: pane.shownStripHeight, sharing: true)) { true }
        else if OmnibarPlacement.current != .separate, pane.verticalTabs == nil, pane.barOrder == .aboveToolbar, (BrowserTabRowField.host(of: view as? BrowserChromeView ?? AgentPaneView.omnibarRow(of: view)) ?? (view as? InternalPageView)?.tabRowField) != nil { view.frame.height >= pane.bounds.height - 1 ? true : nil }
        else { false }
    } else { false }
    return PaneTargetGeometry.expectedHostRect(paneBounds: pane.bounds, isHolding: pane.contentHost.isHolding, fillsPane: fills, hidesStrip: pane.hidesStrip, barOnBottom: pane.barPosition == .bottom, verticalTabWidth: pane.reservedVerticalTabWidth, stripHeight: pane.stripHeight, chromeMetrics: .current, scale: pane.targetBackingScale)
}
func paneTargetHostBounds(for view: NSView, in pane: PaneContentView) -> NSRect {
    if let rect = paneExpectedHostRect(for: view, in: pane) { return CGRect(origin: .zero, size: rect.size) }
    let isNewTab = (view as? AgentPaneView)?.model.newTab != nil
    return PaneTargetGeometry.installHostBounds(paneBounds: pane.bounds, hostBounds: pane.contentHost.contentBounds(for: view), viewSize: view.frame.size, usesTerminalChrome: view is TerminalHostView || (isNewTab && !pane.rowField.liesUnderRow && OmnibarPlacement.current == .separate), preservesPreSized: view is TerminalHostView || isNewTab, projected: { pane.projectedContentSize?() }, chrome: .terminal(hidesStrip: pane.hidesStrip, barOnBottom: pane.barPosition == .bottom, verticalTabWidth: pane.reservedVerticalTabWidth, stripHeightOverride: pane.stripHeight), chromeMetrics: .current, scale: pane.targetBackingScale)
}
extension PaneContentView {
    func syncLayoutAfterSwap(previous: NSView?, incoming view: NSView?) {
        let d = PaneTargetGeometry.swapLayoutDecision(currentHostFrame: contentHost.frame, expectedHostFrame: view.flatMap { paneExpectedHostRect(for: $0, in: self) }, viewFrame: view?.frame, currentHostBounds: contentHost.bounds, chromeInvolvesRowSharing: (previous is PaneTabRowSharing) != (view is PaneTabRowSharing) || (previous as? PaneTabRowSharing)?.tabRowToolsWidth != (view as? PaneTabRowSharing)?.tabRowToolsWidth || (previous as? PaneTabRowSharing)?.tabRowHoleFill != (view as? PaneTabRowSharing)?.tabRowHoleFill || (view as? AgentPaneView).map({ $0.model.tabRow.tabsShown != !stripView.isHidden }) == true, chromeInvolvesToolbarEdge: previous is any ToolbarEdgeHosting || view is any ToolbarEdgeHosting, chromeInvolvesRowField: OmnibarPlacement.current != .separate || rowField.liesUnderRow || rowField.shownOwnRow != nil, hasActiveHoldOrCover: paintHold.kept != nil || launchImageView != nil)
        guard d.needsLayout else { return }; needsLayout = true
        if d.syncNow, window != nil, paintHold.kept == nil, !contentHost.isHolding { layoutSubtreeIfNeeded() }
    }
}
private func paneRevealHostRect(_ pane: PaneContentView) -> CGRect {
    let row = pane.content.map { pane.contentHost.keepsOutOfTabRowInHold($0) } ?? false ? nil : pane.tabRowSharer, fills = pane.isBandActive || (row?.drawsInTabRow(room: pane.bounds.width - pane.toolbarWidth(shown: pane.shownStripHeight, sharing: true)) ?? false)
    return PaneTargetGeometry.contentHostRect(in: pane.bounds, chrome: .init(hidesStrip: pane.hidesStrip, barOnBottom: pane.barPosition == .bottom, verticalTabWidth: pane.reservedVerticalTabWidth, fillsPane: fills, stripHeightOverride: pane.stripHeight), chromeMetrics: .current, scale: pane.targetBackingScale)
}
private func paneExpectedRevealContentSize(_ pane: PaneContentView) -> CGSize? { pane.bounds.width >= 1 && pane.bounds.height >= 1 ? paneRevealHostRect(pane).size : nil }
private func preparePaneViewForReveal(_ pane: PaneContentView, targetRect: CGRect, scale: CGFloat) {
    if scale > 0 { pane.explicitBackingScale = scale }; guard targetRect.width >= 1, targetRect.height >= 1 else { return }
    if pane.frame != targetRect { pane.frame = targetRect }; let hostRect = paneRevealHostRect(pane); if pane.contentHost.frame != hostRect { pane.contentHost.frame = hostRect }
    if let active = pane.content, active.superview === pane.contentHost { let target = paneTargetHostBounds(for: active, in: pane); (active as? any RevealPreparable)?.prepareForReveal(targetRect: target, scale: pane.targetBackingScale); if active.frame != target { active.frame = target } }
}

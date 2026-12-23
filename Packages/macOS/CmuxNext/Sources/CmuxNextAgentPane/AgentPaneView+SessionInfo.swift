public import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// Session Info drawn by the App over the agent pane (``AgentPaneSessionInfo``,
/// ``AgentPaneSessionInfoPanel``). The page decides whether it shows and what it lists; the view
/// makes the panel while it shows, lays it out from the page's numbers and hands its clicks back.
extension AgentPaneView {
    /// The page hears that this App draws Session Info (`sessionInfoHost`), unless the Debug Settings
    /// toggle keeps the page's own panel.
    var drawsSessionInfo: Bool { AgentPaneTunables.nativeSessionInfo.value }

    /// Follows the page's model for as long as the view lives (called once from init), and the Debug
    /// Settings toggle: a flip tells the loaded page at once, so its own panel draws again (or stops)
    /// with no reload.
    func installSessionInfo() {
        model.sessionInfo.onChange = { [weak self] in self?.applySessionInfo() }
        model.sessionInfo.onOverlays = { [weak self] in self?.applySessionInfoOverlays() }
        model.sessionInfo.onPinch = { [weak self] in self?.layoutSessionInfo() }
        // task-owner: lives as long as the view, cancelled in close(); event-driven (Observation)
        model.sessionInfo.hostObservation = Task { [weak self] in
            for await on in ObservationStream({ AgentPaneTunables.nativeSessionInfo.value }) {
                guard let self else { return }
                // Compared with what the loaded page was last told, so a flip before this first
                // runs is not lost; a page not loaded yet hears it in its load replay.
                if let told = self.model.sessionInfo.announced, told != on { self.announceSessionInfo() }
                self.applySessionInfo()
            }
        }
    }

    /// Tells a loaded page whether the App draws Session Info (its load and `ready` replays).
    func announceSessionInfo() {
        let on = drawsSessionInfo
        model.sessionInfo.announced = on
        deliver([.sessionInfoHost(on)], scripts: [AgentPaneSessionInfo.hostScript(on)])
    }

    /// Makes, updates or removes the panel for the page's last model.
    func applySessionInfo() {
        let holder = model.sessionInfo
        guard drawsSessionInfo, let info = holder.info, info.open else {
            if let panel = holder.panel {
                // The keyboard was in the panel (a click there, then Esc): it goes back to the chat,
                // as the page's Esc gave it to the toggle, not to nothing.
                let hadFocus = (window?.firstResponder as? NSView)?.isDescendant(of: panel) == true
                panel.removeFromSuperview()
                if hadFocus { focusChat() }
                holder.panel = nil
                applyNativeRects()
            }
            return
        }
        let panel = holder.panel ?? makeSessionInfoPanel()
        panel.store.update(info)
        panel.setAccessibilityLabel(info.label)
        layoutSessionInfo()
    }

    private func makeSessionInfoPanel() -> AgentPaneSessionInfoPanel {
        let store = AgentPaneSessionInfoStore()
        store.colors = AgentPaneSessionInfoColors(themeTokens)
        store.send = { [weak self] id in
            self?.forwardSessionInfoAction(id)
        }
        store.sendWithRect = { [weak self] id, paneRect in
            guard let self else { return }
            let pageRect: CGRect?
            if let paneRect {
                let target: NSView = self.page ?? self.webView
                let shown = Self.sessionInfoPageRect(target.convert(paneRect, from: self),
                                                     bounds: target.bounds, flipped: target.isFlipped,
                                                     zoom: CGFloat(self.uiPointerPageZoom))
                // The row shows on the pinch-zoomed screen; the page places its menus in its layout.
                pageRect = Self.sessionInfoLayoutRect(shown, pinch: self.model.sessionInfo.pinch)
            } else {
                pageRect = nil
            }
            self.forwardSessionInfoAction(id, rect: pageRect)
        }
        store.relayout = { [weak self] in self?.layoutSessionInfo() }
        let panel = AgentPaneSessionInfoPanel(store: store)
        store.rectForView = { [weak self, weak panel] view in
            guard let self, let panel else { return nil }
            let rect = panel.convert(view.bounds, from: view)
            return self.convert(rect, from: panel)
        }
        // Above the page and the loading cover, under nothing else the pane draws.
        addSubview(panel, positioned: .above, relativeTo: page ?? webView)
        model.sessionInfo.panel = panel
        return panel
    }

    /// Native keyboard and menu choices carry the same person-input witness as page choices.
    /// The existing check refuses scripted input and calls made outside a current person event.
    func forwardSessionInfoAction(_ id: String, rect: CGRect? = nil, event: NSEvent? = NSApp.currentEvent) {
        AgentPanePersonInput.record(model.transport.gestures, sources: eventSources, event: event)
        deliver([.sessionInfoAction(id, rect: rect)], scripts: [AgentPaneSessionInfo.actionScript(id, rect: rect)])
    }

    /// The pane's theme changed: the panel's ink follows.
    func themeSessionInfo(_ tokens: ThemeTokens) {
        model.sessionInfo.panel?.store.colors = AgentPaneSessionInfoColors(tokens)
    }

    /// Lays the panel out in the page's frame: the page's width from its right edge (less a side
    /// panel's width and the 8 px float margin), from `top` under the header, as tall as its content
    /// up to the page's foot; then where and as large as that shows under the page's trackpad pinch.
    func layoutSessionInfo() {
        guard let panel = model.sessionInfo.panel, let info = panel.store.info else { return }
        let zoom = max(0.25, CGFloat(uiPointerPageZoom))
        let pinch = model.sessionInfo.pinch
        panel.store.zoom = zoom * pinch.scale
        let pageFrame = page?.frame ?? webView.frame
        let laid = Self.sessionInfoFrame(page: pageFrame, info: info,
                                         width: panel.store.width, zoom: zoom, flipped: isFlipped,
                                         content: { [weak panel] width in panel?.fittingHeight(forWidth: width) ?? .greatestFiniteMagnitude })
        let full = Self.sessionInfoPinchedFrame(laid, page: pageFrame, zoom: zoom, pinch: pinch, flipped: isFlipped)
        panel.magnification = pinch.scale
        // Zoomed in, the panel can lie partly or wholly past the page's edges, off its screen: it shows
        // the part on the page, and none at all when none is.
        if pinch == .none {
            panel.isHidden = false
            panel.contentOffset = .zero
            panel.wholeSize = nil
            if panel.frame != full { panel.frame = full }
        } else if let shown = Self.sessionInfoShownPart(full, page: pageFrame, flipped: isFlipped) {
            panel.isHidden = false
            panel.contentOffset = shown.offset
            panel.wholeSize = shown.frame == full ? nil : full.size
            if panel.frame != shown.frame { panel.frame = shown.frame }
        } else {
            panel.isHidden = true
        }
        applySessionInfoOverlays()
    }

    /// `frame` (pane coordinates, laid out from the page's layout numbers) where it shows under the
    /// page's trackpad pinch: moved and scaled as the page's content is (``AgentPaneSessionInfoPinch``).
    /// With no pinch it is `frame`.
    static func sessionInfoPinchedFrame(_ frame: CGRect, page: CGRect, zoom: CGFloat,
                                        pinch: AgentPaneSessionInfoPinch, flipped: Bool) -> CGRect {
        guard pinch != .none else { return frame }
        let scale = max(0.25, zoom)
        let css = CGPoint(x: (frame.minX - page.minX) / scale,
                          y: flipped ? (frame.minY - page.minY) / scale : (page.maxY - frame.maxY) / scale)
        let shown = pinch.shown(css)
        let width = frame.width * pinch.scale
        let height = frame.height * pinch.scale
        let x = page.minX + shown.x * scale
        let y = flipped ? page.minY + shown.y * scale : page.maxY - shown.y * scale - height
        return CGRect(x: x, y: y, width: width, height: height).integral
    }

    /// The part of the pinched panel `full` on the page (pane coordinates), and where that part
    /// starts in the whole panel (points from its left and bottom edges, the panel's own unflipped
    /// coordinates); nil when no part is on the page.
    static func sessionInfoShownPart(_ full: CGRect, page: CGRect, flipped: Bool) -> (frame: CGRect, offset: CGPoint)? {
        let shown = full.intersection(page).integral.intersection(full)
        guard !shown.isNull, shown.width >= 1, shown.height >= 1 else { return nil }
        let offset = CGPoint(x: shown.minX - full.minX,
                             y: flipped ? full.maxY - shown.maxY : shown.minY - full.minY)
        return (shown, offset)
    }

    /// A rect on the pinch-zoomed screen (top-left CSS pixels) in the page's layout, where the page
    /// places what it anchors there.
    static func sessionInfoLayoutRect(_ rect: CGRect, pinch: AgentPaneSessionInfoPinch) -> CGRect {
        guard pinch != .none else { return rect }
        let origin = pinch.layout(rect.origin)
        return CGRect(x: origin.x, y: origin.y, width: rect.width / pinch.scale, height: rect.height / pinch.scale)
    }

    /// Cuts the page's open popups out of the panel (``AgentPaneSessionInfoOverlay``): the panel steps
    /// behind each one where they overlap and is whole again when they close.
    func applySessionInfoOverlays() {
        cutMetalOverlays() // DEBUG: the Metal transcript over the page, Metal only
        guard let panel = model.sessionInfo.panel else { return applyNativeRects() }
        let page = page?.frame ?? webView.frame
        panel.holes = model.sessionInfo.overlays.compactMap { overlay in
            let zoom = pageBoxZoom(overlay.zoom)
            let pane = Self.sessionInfoOverlayRect(overlay.rect, page: page, zoom: zoom, flipped: isFlipped)
            let rect = panel.convert(pane, from: self)
            return rect.intersects(panel.bounds) ? AgentPaneSessionInfoOverlay(rect: rect, radius: overlay.radius * zoom) : nil
        }
        applyNativeRects()
    }

    /// A popup's viewport rect (top-left CSS pixels) in pane coordinates, for a page frame `page`.
    static func sessionInfoOverlayRect(_ rect: CGRect, page: CGRect, zoom: CGFloat, flipped: Bool) -> CGRect {
        let scale = max(0.25, zoom)
        let x = page.minX + rect.minX * scale
        let y = flipped ? page.minY + rect.minY * scale : page.maxY - rect.maxY * scale
        return CGRect(x: x, y: y, width: rect.width * scale, height: rect.height * scale)
    }

    /// Converts a row anchor from its host view to top-left page CSS pixels in either page engine.
    static func sessionInfoPageRect(_ rect: CGRect, bounds: CGRect, flipped: Bool, zoom: CGFloat) -> CGRect {
        let scale = max(0.25, zoom)
        let top = flipped ? rect.minY - bounds.minY : bounds.maxY - rect.maxY
        return CGRect(x: (rect.minX - bounds.minX) / scale, y: top / scale,
                      width: rect.width / scale, height: rect.height / scale)
    }

    /// The panel's frame in the pane for `info` in a page frame `page` (pane coordinates). Its top
    /// is under the header; it is `content`'s height at its width (points), up to the room above
    /// the foot, so it never runs past its last section. With no `content` it takes the whole room.
    static func sessionInfoFrame(page: CGRect, info: AgentPaneSessionInfoModel, width: Double,
                                 zoom: CGFloat, flipped: Bool,
                                 content: ((CGFloat) -> CGFloat)? = nil) -> CGRect {
        let margin = AgentPaneSessionInfoModel.floatMargin * zoom
        let top = CGFloat(info.top) * zoom
        let foot = CGFloat(info.foot ?? AgentPaneSessionInfoModel.floatMargin) * zoom
        let wide = min(CGFloat(width) * zoom, max(0, page.width - 2 * margin))
        let x = max(page.minX + margin, page.maxX - CGFloat(info.side) * zoom - margin - wide)
        let room = max(0, page.height - top - foot)
        let height = min(room, max(0, (content?(wide) ?? room).rounded(.up)))
        let y = flipped ? page.minY + top : page.maxY - top - height
        return CGRect(x: x, y: y, width: wide, height: height).integral
    }

    /// A Chromium page is a window above the pane: it leaves the shared tab row's holes, the panel and
    /// the "act as me" pill uncovered, so they show and take clicks.
    func applyNativeRects() {
        guard let page else { return }
        // The row's holes are the view's; the page may lie elsewhere for a while (held away), so they go where it is now.
        // DEBUG: and the Metal transcript over the page, Metal only.
        page.nativeRects = nativePlaces.map { page.convert($0, from: self) } + metalNativeRects(in: page)
    }

    private var nativePlaces: [CGRect] {
        var places = model.tabRow.holes
        if let badge = actAsMePill.badge, !badge.isHidden, !badge.bounds.isEmpty {
            places.append(convert(badge.bounds, from: badge))
        }
        if let panel = model.sessionInfo.panel, !panel.isHidden {
            // The panel less the page's popups over it, so Chromium draws those whole.
            places += panel.uncoveredRects().map { convert($0, from: panel) }
        }
        return places
    }

    /// Cuts the native UI over the page out of `picture`, a picture of the page about to stand over this view, as the
    /// page's window leaves it: the page's picture has none of it, and a relaunch showed the chat without its header's
    /// buttons (and, Metal only, without its transcript) until the page drew.
    public func keepNativeUI(over picture: NSView) {
        let places = (nativePlaces + metalPlaces).map { picture.convert($0, from: self) }
        guard !places.isEmpty else { return }
        let open = CGMutablePath()
        open.addRects(places)
        let mask = CAShapeLayer()
        mask.frame = picture.bounds
        // Places can overlap, so an even-odd fill of them would cover them again.
        mask.path = CGPath(rect: picture.bounds, transform: nil).subtracting(open)
        picture.layer?.mask = mask
    }
}

extension AgentPaneSessionInfoModel {
    /// The page's `FLOAT_MARGIN`: the panel's inset from the pane's edges, CSS pixels.
    static let floatMargin: CGFloat = 8
}

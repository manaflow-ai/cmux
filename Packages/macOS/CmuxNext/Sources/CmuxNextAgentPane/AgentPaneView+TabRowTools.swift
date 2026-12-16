import AppKit
import CmuxNextDesign
import CmuxNextPages

extension AgentPaneView {
    /// A native button or menu selection is outside the webview's input monitor. Authenticate
    /// its AppKit event before publishing so the ensuing page request can spend one gesture.
    /// Keep this synchronous: a later task no longer has the selection's current event.
    func invokeTabRowTool(_ id: String, menuItemID: String?, event: NSEvent? = NSApp.currentEvent) {
        guard model.tabRow.nativeToolsEnabled, let pageEvents else { return }
        AgentPanePersonInput.record(model.transport.gestures, sources: eventSources, event: event)
        pageEvents.publish(.tabRowToolInvoked(id: id, menuItemId: menuItemID))
    }

    /// Opens the page's own menu or popover for native button `id` (RFD 0207; Leo 2026-12-09: "can you have the swift
    /// buttons then the display is in react? the popover/react?"): the page takes the keyboard first, so its
    /// arrows, typeahead and Escape work at once, then gets the button's frame in its CSS pixels. Above the page's
    /// top when the strip sits over it; the page anchors to its bottom edge.
    /// - Returns: false when the page cannot take it (no page events, no window): the button draws its own menu.
    ///
    /// Measured in the view that shows the chat (``chatCSSGeometry``), never ``webView``: on a chat Chromium shows, that
    /// built a WebKit view no window holds, so every Chromium chat drew the native menu while a WebKit one drew the
    /// page's (Leo 2026-12-10: "there is swift on one pane and react on the other for some reason").
    func openTabRowToolPopup(_ id: String, windowRect: CGRect, folded: [String] = []) -> Bool {
        guard model.tabRow.nativeToolsEnabled, let pageEvents else { return false }
        let (shown, pageZoom) = chatCSSGeometry
        guard shown.window != nil else { return false }
        AgentPanePersonInput.record(model.transport.gestures, sources: eventSources, event: NSApp.currentEvent)
        let local = shown.convert(windowRect, from: nil)
        let zoom = max(0.01, pageZoom)
        let top = shown.isFlipped ? local.minY : shown.bounds.height - local.maxY
        let css = CGRect(x: local.minX / zoom, y: top / zoom, width: local.width / zoom, height: local.height / zoom)
        // The page that draws the popup takes the keyboard (``focusTarget``: Chromium's view when the chat shows there,
        // never the hidden WebKit view, which the window refuses as unseen).
        focusChat()
        pageEvents.publish(.tabRowToolPopup(id: id, rect: css, folded: folded))
        return true
    }

    /// The view the chat's CSS pixels lay out in and their zoom (view points per CSS pixel): the page view on the page
    /// host when Chromium shows the chat (its content fills the page view), the page's WebKit view when WebKit does,
    /// else the pane's own WebKit view. Reads no lazy WebKit view into being.
    var chatCSSGeometry: (view: NSView, zoom: Double) {
        guard let page else { return (webView, webView.pageZoom * webView.magnification) }
        if !page.showsChromium, let webKit = page.webKitViewIfLoaded { return (webKit, webKit.pageZoom * webKit.magnification) }
        return (page, page.pageZoom)
    }

    func bindTabRowPopups() {
        model.tabRowPopups.open = { [weak self] id, rect, folded in self?.openTabRowToolPopup(id, windowRect: rect, folded: folded) ?? false }
        model.tabRowPopups.close = { [weak self] id in self?.closeTabRowToolPopup(id) }
    }

    func unbindTabRowPopups() {
        model.tabRowPopups.open = nil
        model.tabRowPopups.close = nil
        model.tabRowPopups.closed = nil
    }

    /// Closes the page's popup for native button `id` (the same button pressed again).
    func closeTabRowToolPopup(_ id: String) {
        guard let pageEvents else { return }
        pageEvents.publish(.tabRowToolPopup(id: id, rect: nil))
    }
}

import AppKit
import CmuxNextDesign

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
    func openTabRowToolPopup(_ id: String, windowRect: CGRect) -> Bool {
        guard model.tabRow.nativeToolsEnabled, let pageEvents, webView.window != nil else { return false }
        AgentPanePersonInput.record(model.transport.gestures, sources: eventSources, event: NSApp.currentEvent)
        let local = webView.convert(windowRect, from: nil)
        let zoom = max(0.01, webView.pageZoom * webView.magnification)
        let top = webView.isFlipped ? local.minY : webView.bounds.height - local.maxY
        let css = CGRect(x: local.minX / zoom, y: top / zoom, width: local.width / zoom, height: local.height / zoom)
        // The page that draws the popup takes the keyboard (``focusTarget``: Chromium's view when the chat shows there,
        // never the hidden WebKit view, which the window refuses as unseen).
        focusChat()
        pageEvents.publish(.tabRowToolPopup(id: id, rect: css))
        return true
    }

    func bindTabRowPopups() {
        model.tabRowPopups.open = { [weak self] id, rect in self?.openTabRowToolPopup(id, windowRect: rect) ?? false }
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

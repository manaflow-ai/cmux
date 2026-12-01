import AppKit

extension AgentPaneView {
    /// A native button or menu selection is outside the webview's input monitor. Authenticate
    /// its AppKit event before publishing so the ensuing page request can spend one gesture.
    /// Keep this synchronous: a later task no longer has the selection's current event.
    func invokeTabRowTool(_ id: String, menuItemID: String?, event: NSEvent? = NSApp.currentEvent) {
        // Only the page host carried these to the page; the pane's own host has no native tools.
        _ = (id, menuItemID, event)
    }
}

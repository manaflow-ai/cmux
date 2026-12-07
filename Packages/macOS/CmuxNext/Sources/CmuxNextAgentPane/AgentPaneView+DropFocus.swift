public import AppKit
import CmuxNextDesign

// Lawrence, 2026-12-06: "if i drag a file or image in to a chat gui input area, it must immediately
// focus the chat input gui area ... even if that pane wasn't focused, we should focus it". The page
// puts the keys in its message box for a drop it takes (webviews composer/dropFocus.ts); the host
// makes the chat's pane the focused one and its window key, so those keys reach it. Home's message
// box does the same after a drop (MessagesLab PaneHost+DropFocus.swift).
extension AgentPaneView {
    /// A file drop the person made on this chat's page (WebKit or Chromium): its pane takes the focus
    /// through the app's focus model. Set by the pane that shows the chat, on each show.
    public var onDropFocus: (@MainActor () -> Void)? {
        get { model.droppedPaths.onDropFocus }
        set { model.droppedPaths.onDropFocus = newValue }
    }

    /// The person dropped files on the page: the pane takes the focus, then the window comes forward
    /// when it is not key (a drop from Finder leaves cmux behind it). The focus first, as Home does:
    /// a window that becomes key gives the keys to its focus model's target, which is then this chat.
    func takeKeysForDrop() {
        onDropFocus?()
        guard let window, !window.isKeyWindow else { return }
        if !WindowPlacement.noActivate { NSApp.activate() }
        window.makeKeyAndOrderFront(nil)
    }
}

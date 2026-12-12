import AppKit

/// The chats of the workspace a close's hold keeps on screen under the loading cover (the closed workspace, whose tabs
/// stay live until the next workspace draws). A chat on Chromium draws in a child window of its own over its pane, above
/// the cover, which lies in the main window: a click there reached the chat just closed, and a chat that had the
/// keyboard kept it. While the hold keeps the workspace, each such page window lets the pointer through to the cover
/// (`ignoresMouseEvents`) and its page gives up the keyboard; the window takes the pointer again when the hold ends.
@MainActor enum PaintHoldKeptPages {
    /// Stills the page windows of the chats in `kept` until `hold` stops keeping it.
    static func still(_ kept: NSView, until hold: PanePaintHold) {
        guard let window = kept.window else { return }
        let panes = (window.childWindows ?? []).compactMap { child in
            AgentPaneView.chromiumAgentPane(under: child, in: window).flatMap { $0.isDescendant(of: kept) ? (child, $0) : nil }
        }
        for (_, pane) in panes { pane.chromiumPage?.setFocused(false) }
        still(panes.map(\.0), of: kept, until: hold)
    }

    /// `windows` let the pointer through until `hold` stops keeping `kept`; one that already did stays as it was.
    static func still(_ windows: [NSWindow], of kept: NSView, until hold: PanePaintHold) {
        let stilled = windows.filter { !$0.ignoresMouseEvents }
        guard !stilled.isEmpty else { return }
        for window in stilled { window.ignoresMouseEvents = true }
        let restore = { [stilled = stilled.map(Weak.init)] in for window in stilled { window.value?.ignoresMouseEvents = false } }
        if !hold.afterHold(of: kept, restore) { restore() }
    }

    private struct Weak { weak var value: NSWindow?; init(_ value: NSWindow) { self.value = value } }
}

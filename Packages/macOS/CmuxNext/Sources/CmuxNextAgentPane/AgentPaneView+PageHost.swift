public import AppKit
import CmuxNextPages

/// The chat page's focus, engine name and script calls, in whichever view shows it (``page`` when
/// the shared page host shows it, else the pane's own WebKit view).
extension AgentPaneView {
    /// Runs once the chat has painted (``AgentPaneModel/whenPainted(_:)``), the gate the page is
    /// revealed on; the document's own first frame comes earlier and draws an empty chat.
    package func whenPagePainted(_ body: @escaping () -> Void) {
        model.whenPainted(body)
    }

    /// The view that takes the keyboard when the chat is focused: the WebKit view.
    public var focusTarget: NSView { page?.focusView ?? webView }

    /// The engine the chat shows in, for `debug.agent_pane engine`: `cef`, `webkit:<reason>` on the
    /// page host (``PageWebKitReason``), or `webkit:own-host` on the pane's own WebKit host.
    public var engineName: String {
        guard let decision = page?.engineDecision else { return "webkit:own-host" }
        return decision.engine == .cef ? "cef" : "webkit:\(decision.webKitReason?.rawValue ?? "none")"
    }

    /// Gives the chat the keyboard unless ``focusTarget`` already has it.
    public func focusChat() {
        guard let window, window.firstResponder !== focusTarget else { return }
        if let page { page.focusPage() } else { window.makeFirstResponder(webView) }
    }

    /// Whether the app froze this hidden page (hibernation): it runs no script until work for it thaws
    /// it, and ``callPageScript(_:arguments:timeout:)`` thaws it first (``AgentPaneModel/beforePageWork``
    /// is set only while the page is frozen).
    var pageIsFrozen: Bool { model.beforePageWork != nil }

    /// Runs `body` as an async function body in the chat's page, in whichever engine shows it
    /// (``PageWebView/callPageScript(_:arguments:timeout:)``; `timeout` lets a script that awaits on
    /// purpose outlast Chromium's short DevTools default).
    public func callPageScript(_ body: String, arguments: [String: Any] = [:], timeout: Duration? = nil) async throws -> Any? {
        model.beforePageWork?()
        if let page { return try await page.callPageScript(body, arguments: arguments, timeout: timeout) }
        return try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
    }
}

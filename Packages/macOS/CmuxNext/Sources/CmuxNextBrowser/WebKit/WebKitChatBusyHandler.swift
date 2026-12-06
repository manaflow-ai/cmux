import WebKit

/// Whether a WebKit page's AI chat answers (`BrowserChatBusyScript`, in its own content world), into
/// the tab's state (`BrowserNavigationEvent.chatAnswerChanged`).
final class WebKitChatBusyHandler: NSObject, WKScriptMessageHandler {
    private weak var tab: WebKitTab?

    private init(tab: WebKitTab) { self.tab = tab }

    /// The controller keeps the handler; the handler keeps the tab weakly.
    static func install(on tab: WebKitTab, into controller: WKUserContentController) {
        let world = WKContentWorld.world(name: BrowserChatBusyScript.world)
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
        controller.add(WebKitChatBusyHandler(tab: tab), contentWorld: world, name: BrowserChatBusyScript.channel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // Untrusted page data: only a main frame's known word counts.
        guard message.frameInfo.isMainFrame, let word = message.body as? String,
              let answer = BrowserChatAnswer(payload: word) else { return }
        tab?.apply(.chatAnswerChanged(answer))
    }

    static let script = BrowserChatBusyScript.source(
        post: "window.webkit.messageHandlers.\(BrowserChatBusyScript.channel).postMessage(state)",
        ready: "!!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(BrowserChatBusyScript.channel))")
}

/// The main frame's reports a WebKit tab installs: where scrolling settled and whether its AI chat
/// answers.
enum WebKitPageReports {
    static func install(on tab: WebKitTab, into controller: WKUserContentController) {
        WebKitScrollReportHandler.install(on: tab, into: controller)
        WebKitChatBusyHandler.install(on: tab, into: controller)
    }
}

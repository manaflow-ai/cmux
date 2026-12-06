import WebKit

/// The email verification detector in a WebKit page (`VerificationPageScripts`) and the one-time
/// code field watcher (`OneTimeCodeFieldScript`): their own content world, top frame only, so a page
/// cannot call the handler or fake a report. A detector report emits `.verificationPageWaiting` once
/// per document; a watcher report shows or hides macOS's code list under the field (`SystemOneTimeCodeList`).
final class WebKitVerificationHandler: NSObject, WKScriptMessageHandler {
    private weak var tab: WebKitTab?
    /// macOS's code list (the app's one, ``BrowserSharedStores/oneTimeCodes``).
    private let oneTimeCodes: SystemOneTimeCodeList

    private init(tab: WebKitTab, oneTimeCodes: SystemOneTimeCodeList) {
        self.tab = tab
        self.oneTimeCodes = oneTimeCodes
    }

    /// The controller keeps the handler; the handler keeps the tab weakly.
    static func install(on tab: WebKitTab, into controller: WKUserContentController, oneTimeCodes: SystemOneTimeCodeList) {
        let world = WKContentWorld.world(name: VerificationPageScripts.world)
        let post = "window.webkit.messageHandlers.\(VerificationPageScripts.channel).postMessage(report)"
        controller.addUserScript(WKUserScript(source: VerificationPageScripts.detectorScript(post: post), injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: world))
        controller.addUserScript(WKUserScript(source: OneTimeCodeFieldScript.watcherScript(post: post), injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: world))
        controller.add(WebKitVerificationHandler(tab: tab, oneTimeCodes: oneTimeCodes), contentWorld: world, name: VerificationPageScripts.channel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let tab else { return }
        if let report = OneTimeCodeFieldReport(body: message.body) {
            oneTimeCodes.update(report, in: tab, page: message.webView ?? tab.contentView)
        } else if VerificationPageScripts.isWaitingReport(message.body) {
            tab.emit(.verificationPageWaiting)
        }
    }
}

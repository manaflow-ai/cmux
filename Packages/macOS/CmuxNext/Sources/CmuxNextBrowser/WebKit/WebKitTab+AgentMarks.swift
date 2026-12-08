import CmuxNextCompat
import Foundation
import WebKit

/// An agent's marks on a WebKit page, as on Chromium (CEFTab+PasswordFill): its visits name the agent
/// and its session in history (BrowserPageLoads), and none of them colours a link as visited (RFD 0125 D5:
/// agent visits never feed visited-link colour). The mark is the tab's for the rest of its life.
extension WebKitTab {
    public func markAgentDriven() {
        guard !isAgentDriven else { return }
        isAgentDriven = true
        WebKitVisitedLinks.stopAdding(webView)
        darkPagesStore?.markAgentTab(id)
    }

    public func noteAgentSession(_ session: String) { agentSessionID = session }
}

/// WebKit adds each standard load's URL to the page's visited-link store, which colours `:visited`
/// links. The private `_addsVisitedLinks` property (WKWebViewPrivate.h, on by default) turns that off for
/// one web view; a WebKit without it keeps adding, as before.
///
/// The KVC key is `addsVisitedLinks`, not `_addsVisitedLinks`: KVC's setter search for `_addsVisitedLinks`
/// is `set_addsVisitedLinks:` / `_set_addsVisitedLinks:`, which WebKit lacks, so setting it raised
/// NSUnknownKeyException and crashed every agent-driven tab (manaflow-ai/cmux#65913). For
/// `addsVisitedLinks` KVC finds the private `_setAddsVisitedLinks:` and `_addsVisitedLinks` accessors.
enum WebKitVisitedLinks {
    static let key = "addsVisitedLinks"

    static func stopAdding(_ webView: WKWebView) {
        CheckedKVC.set(key, to: false, on: webView)
    }

    /// Whether `webView` adds its loads as visited links (nil: this WebKit has no switch).
    static func adds(_ webView: WKWebView) -> Bool? {
        guard CheckedKVC.hasSetter(webView, forKey: key) else { return nil }
        return (CheckedKVC.get(key, of: webView) as? NSNumber)?.boolValue
    }
}

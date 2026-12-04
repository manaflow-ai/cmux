public import Foundation
import os

/// The New Tab page. A new Chromium tab opens
/// `chrome://newtab/`: an extension that overrides the New Tab page
/// (Momentum, Infinity) shows there; without one the fork loads
/// `CEFNewTabPage.fallbackURL`, a blank page in the Ghostty theme background
/// (`PageBackground`), never Google's New Tab page. The address of either
/// stays `chrome://newtab/` (the shim reports the entry's virtual URL), and
/// the omnibar shows it as empty. WebKit tabs open
/// `about:blank`.
public nonisolated enum BrowserNewTabPage {
    public static let chromiumURL = "chrome://newtab/"
    public static let blankURL = "about:blank"

    /// What a new tab of `engine` loads when the user gave no URL.
    public static func initialURL(for engine: BrowserEngineKind) -> String {
        engine == .cef ? chromiumURL : blankURL
    }

    /// True for the New Tab page and the blank page: the omnibar shows
    /// nothing, the title falls back to "New Tab", history skips it.
    public static func isNewTabPage(_ url: URL?) -> Bool {
        guard let url else { return false }
        return isNewTabPage(url.absoluteString)
    }

    /// The rule is Rust's (cmux-browser-rules `link_routes.rs`, over BrowserLinkRulesFFI). Its answer depends on `text`
    /// alone, so each address asks once: the sidebar asks per row on every pass (one JSON encode, FFI call and JSON
    /// decode each: 1.7% of a busy main thread in a 1,200-workspace session).
    public static func isNewTabPage(_ text: String) -> Bool {
        if let known = answers.withLock({ $0[text] }) { return known }
        let answer = isNewTabPage(text, answer: BrowserLinkRulesFFI.call("is_new_tab_page", ["text": text]))
        answers.withLock { known in
            if known.count >= answersLimit { known.removeAll(keepingCapacity: true) }
            known[text] = answer
        }
        return answer
    }

    /// The library's answers by address; emptied when full (a session shows a few hundred addresses at once).
    private static let answers = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
    private static let answersLimit = 1_024

    /// `answer` is the library's reply. With none (an app FFI release pinned
    /// before the op existed: nightly 4620776893401 showed `chrome://newtab/`
    /// in the omnibar, issue 66268) the tab's own New Tab addresses still read
    /// as the New Tab page, so the omnibar never shows an internal address.
    static func isNewTabPage(_ text: String, answer: Any?) -> Bool {
        (answer as? Bool) ?? addresses.contains(text.lowercased())
    }

    /// The addresses a new tab opens at (``initialURL(for:)``), lowercased.
    static let addresses: Set<String> = [chromiumURL, "chrome://newtab", blankURL]
}

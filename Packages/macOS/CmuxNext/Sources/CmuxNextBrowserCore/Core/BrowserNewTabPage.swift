package import CmuxNextCompat
public import Foundation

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
        if let scheme = url.scheme, scheme == "https" || scheme == "http" || scheme == "file" { return false }
        return isNewTabPage(url.absoluteString)
    }

    /// The rule is Rust's (cmux-browser-rules `link_routes.rs`, over BrowserLinkRulesFFI), asked once
    /// per address: the sidebar asks it for every row's page on each row flush, on the main actor
    /// (RFD 0226 slice 6), and the answer for an address never changes while the app runs.
    public static func isNewTabPage(_ text: String) -> Bool {
        answers.answer(text, ask: ruleAnswer)
    }

    /// One bridge call: the rule's answer for `text`. Ordinary web/file URLs, empty strings, and
    /// canonical New Tab addresses fast-path without JSON FFI.
    static func ruleAnswer(_ text: String) -> Bool {
        if text.isEmpty || text.hasPrefix("https://") || text.hasPrefix("http://") || text.hasPrefix("file://") {
            return false
        }
        if addresses.contains(text) { return true }
        return isNewTabPage(text, answer: BrowserLinkRulesFFI.call("is_new_tab_page", ["text": text]))
    }

    /// The rule's answers by address, shared by every caller in the app.
    static let answers = NewTabPageAnswers()

    /// `answer` is the library's reply. With none (an app FFI release pinned
    /// before the op existed: nightly 4620776893401 showed `chrome://newtab/`
    /// in the omnibar, issue 66268) the tab's own New Tab addresses still read
    /// as the New Tab page, so the omnibar never shows an internal address.
    static func isNewTabPage(_ text: String, answer: Any?) -> Bool {
        (answer as? Bool) ?? addresses.contains(text.lowercased())
    }

    /// Whether a browser tab at `url` may show a hover preview captured from `capturedURL`.
    /// `about:blank` never has visual content; `chrome://newtab/` shows its preview only when the
    /// picture was actually captured for a New Tab URL (never a stale thumbnail from a prior site).
    public static func showsPreview(for url: URL?, capturedURL: String?) -> Bool {
        guard let url, isNewTabPage(url) else { return true }
        guard url.absoluteString.lowercased() != blankURL, let capturedURL else { return false }
        return isNewTabPage(capturedURL)
    }

    /// The addresses a new tab opens at (``initialURL(for:)``), lowercased.
    static let addresses: Set<String> = [chromiumURL, "chrome://newtab", blankURL]
}

/// The New Tab rule's answers, keyed by the exact text asked. The rule is a pure function of its
/// text, so a kept answer never goes stale; a repeated address costs a dictionary lookup instead of
/// a JSON encode, an FFI call and a JSON decode. Callers run on the main actor and off it, so the
/// table is behind a lock. Bounded: past `limit` addresses it starts over (an address is a page's
/// URL, and the app holds far fewer pages than that).
nonisolated final class NewTabPageAnswers: Sendable {
    private let known = Mutex<[String: Bool]>([:])
    let limit: Int

    init(limit: Int = 8_192) {
        self.limit = limit
    }

    /// The answer for `text`: the kept one, else `ask`'s, kept.
    func answer(_ text: String, ask: (String) -> Bool) -> Bool {
        if let kept = known.withLock({ $0[text] }) { return kept }
        let answer = ask(text)
        known.withLock { known in
            if known.count >= limit { known.removeAll(keepingCapacity: true) }
            known[text] = answer
        }
        return answer
    }

    /// Addresses kept now.
    var count: Int { known.withLock { $0.count } }
}

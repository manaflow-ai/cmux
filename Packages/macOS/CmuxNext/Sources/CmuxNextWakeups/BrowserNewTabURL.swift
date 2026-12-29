public import CmuxNextCompat
public import Foundation

/// Shared New Tab URL detection backed by Rust `cmux-browser-rules` (`link_routes.rs`),
/// decoupled from `CmuxNextBrowserCore` so lower-level modules can classify New Tab URLs directly.
public nonisolated struct BrowserNewTabURL {
    public nonisolated init() {}
    public static let chromiumURL = "chrome://newtab/"
    public static let blankURL = "about:blank"

    /// True for the New Tab page and the blank page: the omnibar shows
    /// nothing, the title falls back to "New Tab", history skips it.
    public static func isNewTabPage(_ url: URL?) -> Bool {
        guard let url else { return false }
        if let scheme = url.scheme, scheme == "https" || scheme == "http" || scheme == "file" { return false }
        return isNewTabPage(url.absoluteString)
    }

    /// The rule is Rust's (`cmux-browser-rules` `link_routes.rs`, over `BrowserLinkRulesFFI`), asked once
    /// per address: the sidebar asks it for every row's page on each row flush, on the main actor.
    public static func isNewTabPage(_ text: String) -> Bool {
        answers.answer(text, ask: ruleAnswer)
    }

    /// One bridge call: the rule's answer for `text`. Ordinary web/file URLs, empty strings, and
    /// canonical New Tab addresses fast-path without JSON FFI.
    package static func ruleAnswer(_ text: String) -> Bool {
        if text.isEmpty || text.hasPrefix("https://") || text.hasPrefix("http://") || text.hasPrefix("file://") {
            return false
        }
        if addresses.contains(text) { return true }
        return isNewTabPage(text, answer: BrowserLinkRulesFFI.call("is_new_tab_page", ["text": text]))
    }

    /// The rule's answers by address, shared by every caller in the app.
    package static let answers = NewTabPageAnswers()

    /// `answer` is the library's reply. With none, the tab's own New Tab addresses still read
    /// as the New Tab page.
    package static func isNewTabPage(_ text: String, answer: Any?) -> Bool {
        (answer as? Bool) ?? addresses.contains(text.lowercased())
    }

    /// The addresses a new tab opens at, lowercased.
    package static let addresses: Set<String> = [chromiumURL, "chrome://newtab", blankURL]
}

/// The New Tab rule's answers, keyed by the exact text asked.
package nonisolated final class NewTabPageAnswers: Sendable {
    private let known = Mutex<[String: Bool]>([:])
    package let limit: Int

    package init(limit: Int = 8_192) {
        self.limit = limit
    }

    /// The answer for `text`: the kept one, else `ask`'s, kept.
    package func answer(_ text: String, ask: (String) -> Bool) -> Bool {
        if let kept = known.withLock({ $0[text] }) { return kept }
        let answer = ask(text)
        known.withLock { known in
            if known.count >= limit { known.removeAll(keepingCapacity: true) }
            known[text] = answer
        }
        return answer
    }

    /// Addresses kept now.
    package var count: Int { known.withLock { $0.count } }
}

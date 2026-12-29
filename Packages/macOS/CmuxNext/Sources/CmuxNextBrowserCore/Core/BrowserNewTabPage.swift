public import CmuxNextCompat
public import CmuxNextWakeups
public import Foundation

/// The New Tab page. A new Chromium tab opens `chrome://newtab/`; WebKit tabs open `about:blank`.
public nonisolated enum BrowserNewTabPage {
    public static let chromiumURL = BrowserNewTabURL.chromiumURL
    public static let blankURL = BrowserNewTabURL.blankURL

    /// What a new tab of `engine` loads when the user gave no URL.
    public static func initialURL(for engine: BrowserEngineKind) -> String {
        engine == .cef ? chromiumURL : blankURL
    }

    /// True for the New Tab page and the blank page: the omnibar shows
    /// nothing, the title falls back to "New Tab", history skips it.
    public static func isNewTabPage(_ url: URL?) -> Bool { BrowserNewTabURL.isNewTabPage(url) }

    /// The rule is Rust's (`cmux-browser-rules` `link_routes.rs`), asked once per address.
    public static func isNewTabPage(_ text: String) -> Bool { BrowserNewTabURL.isNewTabPage(text) }

    static func ruleAnswer(_ text: String) -> Bool { BrowserNewTabURL.ruleAnswer(text) }
    static var answers: NewTabPageAnswers { BrowserNewTabURL.answers }
    static func isNewTabPage(_ text: String, answer: Any?) -> Bool { BrowserNewTabURL.isNewTabPage(text, answer: answer) }
    static var addresses: Set<String> { BrowserNewTabURL.addresses }
}

typealias NewTabPageAnswers = CmuxNextWakeups.NewTabPageAnswers

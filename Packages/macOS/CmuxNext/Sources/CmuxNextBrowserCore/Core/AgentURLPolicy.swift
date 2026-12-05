public import Foundation

/// Pages an agent-driven tab never loads, shows or scripts: Chromium's own
/// WebUI, extension and DevTools pages (plans/cmux-next/passwords.md,
/// section 2). `chrome://password-manager` can put a device-auth prompt in
/// front of the person and then hand a saved password or a CSV export to its
/// script; `chrome://extensions` and `chrome://settings` change the profile.
/// One rule for every agent path: navigate, Back/Forward targets, reload and
/// evaluate while one shows, and a commit that reaches one anyway. The rule is Rust's
/// (cmux-tui/crates/cmux-browser-rules `agent_url.rs`, op `browser_rules_agent_url_refuses`).
public nonisolated struct AgentURLPolicy {
    public nonisolated init() {}
    /// What an agent-driven tab shows instead of a refused page.
    public static let replacementURL = URL(string: BrowserNewTabPage.blankURL)

    /// Whether an agent path refuses `url`; closed (true) when the library does not answer.
    public static func refuses(_ url: URL) -> Bool { refuses(url.absoluteString) }

    public static func refuses(_ text: String) -> Bool {
        BrowserLinkRulesFFI.rules("agent_url_refuses", ["url": text]) as? Bool ?? true
    }
}

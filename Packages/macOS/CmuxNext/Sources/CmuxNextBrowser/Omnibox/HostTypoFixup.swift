import Foundation
import CmuxNextCompat

/// Fixes a mistyped top-level domain in text the user typed into the
/// address bar or the palette (`example.con` loads `example.com`), with
/// Firefox's table (`URIFixup.sys.mjs`, `fixupTypos`).
///
/// Only the host's last label changes; scheme, port, path, query and
/// fragment stay as typed. Nothing changes when the last label is a real
/// top-level domain, the host ends with an explicit
/// dot, the host is an IP literal or a single label (`localhost`), the
/// text has userinfo, whitespace or a scheme other than http(s), or the
/// text is a file path. Callers apply it only to typed text: never to
/// pasted text, clicked links, bookmarks, history rows or agent input.
nonisolated enum HostTypoFixup {
    struct Fix: Equatable, Sendable {
        /// The typed text with the last host label replaced.
        var text: String
        /// The host as typed, lowercased (`example.con`).
        var typedHost: String
    }

    /// The fixed text, or nil when `text` has nothing to fix. The table and the rules are Rust's
    /// (cmux-browser-rules `address.rs`, op `browser_rules_host_typo_fix`).
    static func fix(_ text: String) -> Fix? {
        guard let reply = BrowserLinkRulesFFI.rules("host_typo_fix", ["text": text]) as? [String: Any],
              let fixed = reply["text"] as? String, let typedHost = reply["typedHost"] as? String else { return nil }
        return Fix(text: fixed, typedHost: typedHost)
    }
}

public extension String {
    /// This label (any case, ASCII or punycode) is a delegated top-level domain (the IANA root zone, cmux-browser-rules `address.rs`).
    nonisolated var isTopLevelDomain: Bool {
        BrowserLinkRulesFFI.rules("is_top_level_domain", ["label": self]) as? Bool ?? false
    }
}

/// Typed hosts the omnibar already fixed. Typing one again means the user
/// wants that host, so it is not fixed a second time. One per suggestion
/// engine (per browser profile; incognito has its own), in memory only.
public nonisolated final class HostTypoMemory: Sendable {
    private let fixed = Mutex<Set<String>>([])

    public init() {}

    public func allowsFix(of typedHost: String) -> Bool {
        fixed.withLock { !$0.contains(typedHost.lowercased()) }
    }

    public func recordFix(of typedHost: String) {
        _ = fixed.withLock { $0.insert(typedHost.lowercased()) }
    }
}

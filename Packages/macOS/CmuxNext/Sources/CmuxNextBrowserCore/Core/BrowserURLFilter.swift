public import Foundation

/// An organization's URL blocklist and allowlist in Chrome's filter format
/// (Chrome's `URLBlocklist` / `URLAllowlist` policies, support.google.com/chrome/a/answer/9942583).
/// The rules (parsing a filter, the host, port, path and query match, the more specific filter winning,
/// cmux's own pages and `about:` never blocked) are Rust's: cmux-tui/crates/cmux-browser-rules
/// `url_filter.rs`, ops `browser_rules_url_filter_*` over ``BrowserLinkRulesFFI``.
///
/// ```swift
/// let filter = BrowserURLFilter(blocklist: ["*"], allowlist: ["example.com"])
/// filter.blocks(URL(string: "https://www.example.com/a")!)  // false
/// filter.blocks(URL(string: "https://other.org")!)          // true
/// ```
public nonisolated struct BrowserURLFilter: Sendable, Hashable {
    /// No filter: every URL loads.
    public static let none = BrowserURLFilter(blocklist: [], allowlist: [])

    private let blocklist: [String]
    private let allowlist: [String]

    /// - Parameters:
    ///   - blocklist: Chrome `URLBlocklist` filters; an unreadable filter is ignored.
    ///   - allowlist: Chrome `URLAllowlist` filters, exceptions to the blocklist.
    public init(blocklist: [String], allowlist: [String]) {
        self.blocklist = blocklist
        self.allowlist = allowlist
    }

    private var lists: [String: Any] { ["blocklist": blocklist, "allowlist": allowlist] }

    /// True when no filter is set.
    public var isEmpty: Bool {
        guard !blocklist.isEmpty else { return true }
        return BrowserLinkRulesFFI.rules("url_filter_is_empty", lists) as? Bool ?? false
    }

    /// Whether the organization blocks loading `url`. Closed when the library does not answer.
    public func blocks(_ url: URL) -> Bool {
        guard !blocklist.isEmpty else { return false }
        return BrowserLinkRulesFFI.rules("url_filter_blocks", lists.merging(["url": url.absoluteString]) { $1 }) as? Bool ?? true
    }
}

import Foundation

/// The `browser.siteEngines` sites that open in WebKit, as Settings > Browser lists them read-only
/// above the person's own `browser.learnedWebKitSites` ("Sites Moved to WebKit"). Spotify, Netflix
/// and the other protected-media defaults open in WebKit through these rules, not through the learned
/// list, so without them the row looked empty and Spotify looked missing.
///
/// Read from the same ``BrowserSiteEngines`` the router picks a tab's engine by (`BrowserDRMFallback`
/// merges the learned hosts into it), so the page never keeps a second copy of the defaults.
extension BrowserSiteEngines {
    /// One site a `browser.siteEngines` rule sends to WebKit.
    public struct WebKitSite: Sendable, Hashable {
        /// The rule's pattern: a host (`spotify.com`) or a host with a path (`amazon.com/gp/video`).
        public let pattern: String
        /// The rule is one of the built-in defaults (``fallback``), not one the person wrote.
        public let builtIn: Bool

        public init(pattern: String, builtIn: Bool) {
            self.pattern = pattern
            self.builtIn = builtIn
        }
    }

    /// The WebKit sites of these rules (`browser.siteEngines`, before the learned hosts merge in),
    /// built-in first, each group by pattern. Learned hosts are not among them: the page lists those
    /// as the person's own rows.
    public var webKitSites: [WebKitSite] {
        rules.filter { $0.value == .webkit }
            .map { WebKitSite(pattern: $0.key, builtIn: Self.fallback.rules[$0.key] == .webkit) }
            .sorted { ($0.builtIn ? 0 : 1, $0.pattern) < ($1.builtIn ? 0 : 1, $1.pattern) }
    }

    /// The page's `browser_webkit_sites` host list: `[{ "site": "spotify.com", "built_in": true }]`.
    public var webKitSitesJSON: JSONValue {
        .array(webKitSites.map { .object(["site": .string($0.pattern), "built_in": .bool($0.builtIn)]) })
    }
}

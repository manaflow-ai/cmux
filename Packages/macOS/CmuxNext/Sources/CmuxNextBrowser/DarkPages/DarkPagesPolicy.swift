public import Foundation

/// A person's explicit Dark Page choice for one host. Nil means no per-site override.
public nonisolated enum DarkPageSiteChoice: String, Codable, Hashable, Sendable {
    /// Force Dark Page on for this host.
    case on
    /// Keep Dark Page off for this host even when automatic mode is active.
    case off
}

/// What Dark Pages should do for a given navigation.
public nonisolated enum DarkPageDecision: String, Equatable, Sendable {
    /// Darken the page directly with the dark-mode engine.
    case on
    /// Inspect the page's own background; darken only when it is light.
    case auto
    /// Leave the page alone because it already ships a dark theme.
    case own
    /// Keep the dark-mode engine off.
    case off
}

/// Pure decision policy for Dark Pages: determines whether a page should be darkened, checked,
/// left to its own dark theme, or kept off.
public nonisolated struct DarkPagesPolicy {
    public nonisolated init() {}
    /// Decides what Dark Pages should do for `url`.
    public static func decide(
        autoWhenDark: Bool,
        windowIsDark: Bool,
        url: URL?,
        isAgentDriven: Bool,
        siteChoice: DarkPageSiteChoice?,
        knownDarkSites: DarkPagesKnownSites
    ) -> DarkPageDecision {
        guard !isAgentDriven, let url, let host = eligibleHost(for: url) else { return .off }
        switch siteChoice {
        case .on:
            return .on
        case .off:
            return .off
        case nil:
            guard autoWhenDark, windowIsDark else { return .off }
            return knownDarkSites.contains(host) ? .own : .auto
        }
    }

    /// Returns the normalized host for an eligible `http`/`https` URL, or `nil` for non-web pages.
    public static func eligibleHost(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host() else { return nil }
        let normalized = DarkPagesKnownSites.normalize(host)
        return normalized.isEmpty ? nil : normalized
    }
}

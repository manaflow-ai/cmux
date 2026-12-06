public import Foundation

/// HTTPS-First ("Always use secure connections", CMUX-2526): upgrades plain
/// `http://` navigations to `https://` and warns before falling back to an
/// insecure connection.
///
/// - `off`: plain HTTP loads without an upgrade or interstitial.
/// - `balanced` (default, matching Chrome 154+): upgrades public `http://`
///   sites and warns on fallback; exempts loopback, LAN and `.local`/`.ts.net`
///   hosts (`BrowserHostReach.isLocal`).
/// - `strict`: upgrades every `http://` site (including local hosts) and warns
///   before any plain HTTP connection.
public nonisolated enum BrowserHTTPSFirstMode: String, CaseIterable, Hashable, Sendable {
    case off
    case balanced
    case strict

    /// `cmux_shim_set_https_first(mode)`: 0 off, 1 balanced, 2 strict.
    public var shimMode: Int32 {
        switch self {
        case .off: 0
        case .balanced: 1
        case .strict: 2
        }
    }

    /// Returns the `https://` URL to attempt for `url`, or nil when `url`
    /// should not be upgraded (not `http:`, exempted by mode, or the person
    /// already chose to proceed to its host over HTTP this run).
    public func upgradedURL(for url: URL, proceededHosts: Set<String> = []) -> URL? {
        guard self != .off, url.scheme?.lowercased() == "http", let reach = BrowserHostReach(url: url) else { return nil }
        if self == .balanced, reach.isLocal { return nil }
        if proceededHosts.contains(reach.host) { return nil }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url
    }

    /// Returns the plain `http://` URL corresponding to an upgraded `https://`
    /// address, preserving host, path, query and fragment (clearing `:443`).
    public static func insecureFallbackURL(for httpsURL: URL) -> URL? {
        guard httpsURL.scheme?.lowercased() == "https",
              var components = URLComponents(url: httpsURL, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "http"
        if components.port == 443 { components.port = nil }
        return components.url
    }

    /// Whether a download from `url` initiated on `pageURL` should warn as an
    /// insecure HTTP or mixed-content download (CMUX-2530). Local/private
    /// hosts are exempt, matching Chrome's `IsOriginSecure`/private-host rule.
    public func insecureDownloadDanger(for url: URL, fromPage pageURL: URL?) -> BrowserDownloadDanger? {
        guard url.scheme?.lowercased() == "http",
              let reach = BrowserHostReach(url: url), reach.isPublic else { return nil }
        if pageURL?.scheme?.lowercased() == "https" { return .mixedContent }
        return self == .off ? nil : .insecureConnection
    }
}

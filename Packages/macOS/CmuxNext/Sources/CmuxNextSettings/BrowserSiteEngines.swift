public import CmuxNextCompat
public import Foundation

/// `browser.siteEngines` in cmux.json: sites that open in a set engine whatever
/// `browser.defaultEngine` says. One object of site pattern to engine:
///
/// ```json
/// "browser": { "siteEngines": { "spotify.com": "webkit", "amazon.com/gp/video": "webkit", "example.com": "chromium" } }
/// ```
///
/// A pattern is a host, optionally with a path prefix: `spotify.com` matches `spotify.com` and
/// every subdomain (`open.spotify.com`); `amazon.com/gp/video` matches only paths at or under
/// `/gp/video`. A leading `*.` and a scheme are ignored. The most specific pattern wins (the
/// longest host, then the longest path). Only `http` and `https` pages match.
///
/// The default sends sites whose protected (DRM) media does not play in cmux's Chromium to WebKit.
/// Chromium loads the Widevine CDM and gets MediaKeys, but it has no VMP signing, so a license
/// server that enforces VMP never answers its license request: Spotify plays a track's clear lead
/// (about 10 s), stalls, and skips to the next track (issue 57785; plans/cmux-next/browser.md,
/// open question 6). Setting the key replaces the whole list, so a person can remove a default site.
public nonisolated struct BrowserSiteEngines: Sendable, Hashable {
    /// Normalized pattern (lowercase host, optional `/path`) to engine.
    public let rules: [String: BrowserDefaultEngine]
    /// `browser.learnedWebKitSites`, read with the rules (BrowserSiteEngines+Learned.swift): not
    /// part of ``rules`` until ``learning(_:)`` merges them.
    public internal(set) var learned: [String] = []

    /// Every protected-media site on WebKit: `siteEnginesDefault`, from
    /// schemas/settings/source/browser.json (SettingsSchema+Browser.generated.swift).
    public static let fallback = BrowserSiteEngines(rules: (siteEnginesDefault.objectValue ?? [:]).compactMapValues {
        $0.stringValue.flatMap(BrowserDefaultEngine.init(rawValue:))
    })

    /// - Parameter rules: Site pattern to engine; patterns are normalized (lowercase, no scheme,
    ///   no `*.`, no trailing `/`), and one that is empty after that is dropped.
    ///
    /// Rust answers the normalizing, matching and parse (cmux-config `app_ops/site_engines.rs`,
    /// the `site_engines.*` ops), so the app and the daemon pick the same engine.
    public init(rules: [String: BrowserDefaultEngine]) {
        let reply = SettingsRust.answer("site_engines.normalized", ["rules": .object(rules.mapValues { .string($0.rawValue) })])
        self.rules = Self.engines(reply["rules"])
    }

    private init(normalized: [String: BrowserDefaultEngine]) { rules = normalized }

    /// The engine the most specific rule gives `url`, nil when no rule matches (the default
    /// engine decides).
    ///
    /// - Parameter url: The page a tab opens.
    /// - Returns: The rule's engine, or nil.
    public func engine(for url: URL?) -> BrowserDefaultEngine? {
        guard let url, let scheme = url.scheme, let host = url.host else { return nil }
        let reply = SettingsRust.answer("site_engines.engine", [
            "rules": jsonValue, "scheme": .string(scheme), "host": .string(host), "path": .string(url.path),
        ])
        return reply["engine"]?.stringValue.flatMap(BrowserDefaultEngine.init(rawValue:))
    }

    /// The value cmux.json holds for these rules.
    public var jsonValue: JSONValue {
        .object(rules.mapValues { .string($0.rawValue) })
    }

    /// Parses the `browser` section. A missing key is the default with no diagnostic; a value
    /// that is not an object is the default plus a diagnostic; an entry whose engine is not
    /// `chromium` or `webkit` is left out, with a diagnostic.
    static func parse(_ root: JSONValue) -> (BrowserSiteEngines, [SettingsDiagnostic]) {
        let browser = root["browser"].map { JSONValue.object(["browser": $0]) } ?? .object([:])
        let reply = SettingsRust.answer("site_engines.read", ["root": browser])
        let diagnostics = (reply["problems"]?.arrayValue ?? []).compactMap(\.stringValue).map {
            SettingsDiagnostic(kind: .invalidValue, path: "browser.siteEngines", message: $0)
        }
        var parsed = fallback
        if case .object? = reply["rules"] { parsed = BrowserSiteEngines(normalized: engines(reply["rules"])) }
        let (learned, learnedDiagnostics) = parseLearned(root)
        parsed.learned = learned
        return (parsed, diagnostics + learnedDiagnostics)
    }

    private static func engines(_ value: JSONValue?) -> [String: BrowserDefaultEngine] {
        (value?.objectValue ?? [:]).compactMapValues { $0.stringValue.flatMap(BrowserDefaultEngine.init(rawValue:)) }
    }
}

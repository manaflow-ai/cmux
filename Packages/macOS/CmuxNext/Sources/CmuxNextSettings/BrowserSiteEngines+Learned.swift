public import CmuxNextCompat
import Foundation

/// `browser.learnedWebKitSites`: hosts whose protected (DRM) media failed in a Chromium tab. The tab
/// moved to WebKit in place and the app added its host here (CmuxNextBrowserTabs
/// `BrowserDRMFallback`), so the next visit opens in WebKit at once. The person sees and removes them
/// in Settings > Browser ("Sites Moved to WebKit") or with `cmux settings`.
///
/// ```json
/// "browser": { "learnedWebKitSites": ["listen.tidal.com", "www.deezer.com"] }
/// ```
extension BrowserSiteEngines {
    /// These rules plus each learned host on WebKit. A host a rule already names, or one a rule
    /// sends to Chromium (the person's choice), stays as the rules say; a pattern with a path is no
    /// host and is left out. The daemon merges the same way (cmux-tui-core `browser_site_engines`).
    ///
    /// - Parameter hosts: The learned hosts.
    /// - Returns: The rules a tab's engine is picked by.
    public func learning(_ hosts: [String]) -> BrowserSiteEngines {
        var merged = rules
        for host in hosts {
            let pattern = Self.learnedPattern(host)
            guard let pattern, merged[pattern] == nil, BrowserSiteEngines(rules: merged).engine(for: URL(string: "https://\(pattern)/")) != .chromium else {
                continue
            }
            merged[pattern] = .webkit
        }
        var made = merged == rules ? self : BrowserSiteEngines(rules: merged)
        made.learned = learned
        return made
    }

    /// The host a learned entry names, lowercase with no scheme, `*.` or trailing dot; nil when it
    /// names none (empty, a path, a space).
    public static func learnedPattern(_ host: String) -> String? {
        var text = host.trimmingCharacters(in: .whitespaces).lowercased()
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        if text.hasPrefix("*.") { text.removeFirst(2) }
        while text.hasSuffix(".") || text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty, !text.contains("/"), !text.contains(where: \.isWhitespace) else { return nil }
        return text
    }

    /// Reads `browser.learnedWebKitSites`: missing is empty with no diagnostic; a value that is not
    /// a list of hosts keeps its hosts and says what it left out.
    static func parseLearned(_ root: JSONValue) -> ([String], [SettingsDiagnostic]) {
        guard let value = root.value(at: learnedPath) else { return (learnedDefault, []) }
        let path = learnedPath.joined(separator: ".")
        guard let list = value.arrayValue else {
            return (learnedDefault, [SettingsDiagnostic(kind: .invalidValue, path: path, message: "expected a list of hosts")])
        }
        var hosts: [String] = [], problems: [SettingsDiagnostic] = []
        for entry in list {
            guard let host = entry.stringValue.flatMap(learnedPattern) else {
                problems.append(SettingsDiagnostic(kind: .invalidValue, path: path, message: "\(entry.compactText): expected a host"))
                continue
            }
            if !hosts.contains(host) { hosts.append(host) }
        }
        return (hosts, problems)
    }
}

extension BrowserSiteEngines: BrowserSiteEngineMatching {
    public func applyingLearnedSites() -> BrowserSiteEngines { learning(learned) }
}

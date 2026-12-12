import Foundation

/// Sites known to ship their own dark theme (parsed from Dark Reader's `BrowserDarkSites.txt`).
/// Matches exact hosts and subdomains (e.g. `docs.github.com` matches `github.com`).
public nonisolated struct DarkPagesKnownSites: Equatable, Sendable {
    private let hosts: Set<String>

    public init(hosts: Set<String> = []) {
        self.hosts = Set(hosts.map { Self.normalize($0) }.filter { !$0.isEmpty })
    }

    /// Parses a newline-separated host list, ignoring blank lines and `#` comments.
    public static func parse(_ text: String) -> DarkPagesKnownSites {
        var result: Set<String> = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            // Path-scoped entries (e.g. `example.com/app`) apply only to subpaths, not the whole host.
            guard !trimmed.contains("/") else { continue }
            var candidate = trimmed
            if candidate.hasPrefix("*.") {
                candidate = String(candidate.dropFirst(2))
            }
            // Skip remaining wildcard patterns (e.g. `yts.*`) that cannot be matched as a suffix host.
            guard !candidate.contains("*") else { continue }
            let host = normalize(candidate)
            if !host.isEmpty { result.insert(host) }
        }
        return DarkPagesKnownSites(hosts: result)
    }

    /// True when `host` or any parent domain of `host` is in the known-dark list.
    public func contains(_ host: String) -> Bool {
        let normalized = Self.normalize(host)
        guard !normalized.isEmpty else { return false }
        if hosts.contains(normalized) { return true }
        var remainder = Substring(normalized)
        while let dot = remainder.firstIndex(of: ".") {
            remainder = remainder[remainder.index(after: dot)...]
            if hosts.contains(String(remainder)) { return true }
        }
        return false
    }

    public var count: Int { hosts.count }

    static func normalize(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }
}

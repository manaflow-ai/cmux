import Foundation

/// The sites a cookie import keeps (`cmux browser import-cookies --domain`).
///
/// A cookie is kept when a site would send it: its host is one of the
/// domains, a subdomain of one, or (a domain cookie such as `.example.com`)
/// a parent of one. So `--domain app.example.com` keeps `.example.com`
/// sign-in cookies too, and `--domain example.com` keeps `api.example.com`.
/// An empty filter keeps everything.
///
/// ```swift
/// let filter = CookieDomainFilter("github.com, linear.app")
/// filter.keeps(cookie) // true for ".github.com" and "gist.github.com"
/// ```
public struct CookieDomainFilter: Sendable, Equatable {
    /// Lowercased hosts, no scheme, port, path or leading dot.
    public let domains: [String]
    private let index: CookieDomainFilterIndex

    /// - Parameter domains: hosts or URLs; blanks are dropped.
    public init(_ domains: [String]) {
        var seen = Set<String>(minimumCapacity: domains.count)
        var unique: [String] = []
        unique.reserveCapacity(domains.count)
        for raw in domains {
            guard let normalized = Self.host(raw), seen.insert(normalized).inserted else { continue }
            unique.append(normalized)
        }
        self.domains = unique
        self.index = CookieDomainFilterIndex(domains: unique)
    }

    /// Parses a comma- or space-separated list (the CLI's `--domain` value).
    public init(_ list: String) {
        var items: [String] = []
        var tokenStart = list.startIndex
        var idx = list.startIndex
        while idx < list.endIndex {
            let ch = list[idx]
            if ch == "," || ch == " " || ch == "\n" {
                if tokenStart < idx { items.append(String(list[tokenStart..<idx])) }
                idx = list.index(after: idx)
                tokenStart = idx
            } else {
                idx = list.index(after: idx)
            }
        }
        if tokenStart < list.endIndex { items.append(String(list[tokenStart..<list.endIndex])) }
        self.init(items)
    }

    public static func == (lhs: CookieDomainFilter, rhs: CookieDomainFilter) -> Bool {
        lhs.domains == rhs.domains
    }

    /// Whether the filter keeps every cookie.
    public var keepsAll: Bool { domains.isEmpty }

    /// Whether a site in the filter would send `cookie`.
    /// For CHIPS partitioned cookies, match the partition's top-level site so
    /// `--domain example.com` imports embedded cookies scoped to `example.com`
    /// and never leaks cookies partitioned under unrelated top-level sites.
    public func keeps(_ cookie: ImportedCookie) -> Bool {
        guard !keepsAll else { return true }
        if let partitionSite = cookie.partitionTopLevelSite {
            return index.matchesPartitionSite(partitionSite)
        }
        return index.matchesCookieDomain(cookie.domain)
    }

    /// `https://Example.com:443/x` → `example.com`; nil for a blank or a value with no host.
    static func host(_ raw: String) -> String? {
        let fast: String?? = raw.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            guard let extracted = CookieDomainFilterIndex.extractASCIIHostRange(buf) else { return nil }
            guard let range = extracted else { return .some(nil) }
            return .some(CookieDomainFilterIndex.lowercasedASCIIString(buf, range: range))
        } ?? nil
        if let fast { return fast }
        return hostSlow(raw)
    }

    private static func hostSlow(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        if text.contains("://"), let host = URL(string: text)?.host() { text = host }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        if let colon = text.firstIndex(of: ":") { text = String(text[..<colon]) }
        while text.hasPrefix(".") { text.removeFirst() }
        if text.hasPrefix("*.") { text.removeFirst(2) }
        return text.isEmpty ? nil : text
    }
}

public import Foundation

/// Builds a frecency-ranked history feed for the New Tab page, combining rolled-up site roots
/// (aggregating visits across deep pages of the same host) with top individual pages.
/// Scores are quantized at 1-minute resolution so ``AgentPaneNewTabText`` keeps sharing encoded
/// payloads across rapid New Tab opens, and bookmarks stay in ``AgentPaneOmnibar/bookmarks``
/// rather than duplicating into ``AgentPaneOmnibar/history``.
public nonisolated struct NewTabHistoryFeed {
    public nonisolated init() {}
    /// One visited page supplied by the app's history store.
    public struct Entry: Sendable {
        public var url: URL
        public var title: String?
        public var visits: Int
        public var typed: Int
        public var lastVisit: Date
        public var dedupeKey: String

        public init(url: URL, title: String?, visits: Int, typed: Int, lastVisit: Date, dedupeKey: String) {
            self.url = url
            self.title = title
            self.visits = visits
            self.typed = typed
            self.lastVisit = lastVisit
            self.dedupeKey = dedupeKey
        }
    }

    /// Maximum newest history entries scanned per build to keep Cmd-T main-thread work bounded.
    private static let maxScannedEntries = 1_500

    /// Returns up to `limit` pages sorted by descending personal frecency.
    public static func pages(
        entries: [Entry],
        bookmarkedKeys: Set<String> = [],
        now: Date = Date(),
        limit: Int = AgentPaneOmnibar.maximumHistoryEntries,
        icon: (URL) -> String?
    ) -> [AgentPaneOmnibar.Page] {
        guard limit > 0, !entries.isEmpty else { return [] }
        let quantizedNow = Date(
            timeIntervalSinceReferenceDate: (now.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60
        )

        struct OriginAggregate {
            var rootURL: URL
            var rootKey: String
            var hasHTTPS: Bool
            var visits: Int = 0
            var typed: Int = 0
            var lastVisit: Date = .distantPast
            var bestTitle: String?
            var bestTitleVisits: Int = -1
            var rootTitle: String?
            var bookmarked: Bool = false
        }

        struct PageEntry {
            var url: URL
            var title: String?
            var visits: Int
            var typed: Int
            var lastVisit: Date
            var bookmarked: Bool
        }

        var byDedupeKey: [String: PageEntry] = [:]

        func nonEmpty(_ text: String?) -> String? {
            guard let text, !text.isEmpty else { return nil }
            return text
        }

        func normalizedHost(_ url: URL) -> (host: String, port: Int?)? {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let rawHost = url.host(percentEncoded: false)?.lowercased(), !rawHost.isEmpty else { return nil }
            let host = rawHost.hasPrefix("www.") && rawHost.split(separator: ".").count > 2
                ? String(rawHost.dropFirst(4))
                : rawHost
            return (host, url.port)
        }

        func makeRootURL(scheme: String, host: String, port: Int?) -> URL? {
            var components = URLComponents()
            components.scheme = scheme
            components.host = host
            components.port = port
            components.path = "/"
            return components.url
        }

        func isRootPath(_ url: URL) -> Bool {
            let path = url.path(percentEncoded: false)
            return (path.isEmpty || path == "/") && url.query(percentEncoded: false) == nil
        }

        for entry in entries.prefix(maxScannedEntries) {
            let visits = max(entry.visits, 1)
            let typed = max(entry.typed, 0)
            let title = nonEmpty(entry.title)
            let isBookmarked = bookmarkedKeys.contains(entry.dedupeKey)
            if var existing = byDedupeKey[entry.dedupeKey] {
                existing.visits = max(existing.visits, visits)
                existing.typed = max(existing.typed, typed)
                existing.bookmarked = existing.bookmarked || isBookmarked
                if entry.lastVisit > existing.lastVisit {
                    existing.lastVisit = entry.lastVisit
                    existing.title = title ?? existing.title
                } else if existing.title == nil {
                    existing.title = title
                }
                byDedupeKey[entry.dedupeKey] = existing
            } else {
                byDedupeKey[entry.dedupeKey] = PageEntry(
                    url: entry.url,
                    title: title,
                    visits: visits,
                    typed: typed,
                    lastVisit: entry.lastVisit,
                    bookmarked: isBookmarked
                )
            }
        }

        var origins: [String: OriginAggregate] = [:]
        for item in byDedupeKey.values {
            guard let (host, port) = normalizedHost(item.url) else { continue }
            let originKey = port.map { "\(host):\($0)" } ?? host
            let isHTTPS = item.url.scheme?.lowercased() == "https"
            let preferredScheme = isHTTPS ? "https" : "http"
            guard let candidateRoot = makeRootURL(scheme: preferredScheme, host: host, port: port) else { continue }
            var agg = origins[originKey] ?? OriginAggregate(rootURL: candidateRoot, rootKey: originKey, hasHTTPS: isHTTPS)
            if isHTTPS && !agg.hasHTTPS, let upgraded = makeRootURL(scheme: "https", host: host, port: port) {
                agg.rootURL = upgraded
                agg.hasHTTPS = true
            }
            agg.visits += item.visits
            agg.typed += item.typed
            if item.lastVisit > agg.lastVisit { agg.lastVisit = item.lastVisit }
            agg.bookmarked = agg.bookmarked || item.bookmarked
            if let title = nonEmpty(item.title) {
                if isRootPath(item.url), agg.rootTitle == nil { agg.rootTitle = title }
                if item.visits > agg.bestTitleVisits {
                    agg.bestTitle = title
                    agg.bestTitleVisits = item.visits
                }
            }
            origins[originKey] = agg
        }

        for agg in origins.values {
            let title = agg.rootTitle ?? agg.bestTitle
            if var existing = byDedupeKey[agg.rootKey] {
                existing.visits = max(existing.visits, agg.visits)
                existing.typed = max(existing.typed, agg.typed)
                existing.lastVisit = max(existing.lastVisit, agg.lastVisit)
                existing.bookmarked = existing.bookmarked || agg.bookmarked
                if existing.title == nil { existing.title = title }
                byDedupeKey[agg.rootKey] = existing
            } else if agg.visits >= 2 || agg.typed >= 1 || agg.bookmarked {
                byDedupeKey[agg.rootKey] = PageEntry(
                    url: agg.rootURL,
                    title: title,
                    visits: agg.visits,
                    typed: agg.typed,
                    lastVisit: agg.lastVisit,
                    bookmarked: agg.bookmarked
                )
            }
        }

        struct Candidate {
            var url: URL
            var title: String?
            var visits: Int
            var typed: Int
            var frecency: Int
            var bookmarked: Bool
        }

        let candidates: [Candidate] = byDedupeKey.values.map { item in
            let score = frecencyScore(
                visits: item.visits,
                typed: item.typed,
                lastVisit: item.lastVisit,
                now: quantizedNow,
                bookmarked: item.bookmarked
            )
            return Candidate(
                url: item.url,
                title: item.title,
                visits: item.visits,
                typed: item.typed,
                frecency: score,
                bookmarked: item.bookmarked
            )
        }
        .sorted { lhs, rhs in
            if lhs.frecency != rhs.frecency { return lhs.frecency > rhs.frecency }
            if lhs.typed != rhs.typed { return lhs.typed > rhs.typed }
            if lhs.visits != rhs.visits { return lhs.visits > rhs.visits }
            return lhs.url.absoluteString < rhs.url.absoluteString
        }

        var iconByOrigin: [String: String?] = [:]
        var result: [AgentPaneOmnibar.Page] = []
        result.reserveCapacity(min(limit, candidates.count))
        for item in candidates.prefix(limit) {
            let originKey: String
            if let host = item.url.host(percentEncoded: false)?.lowercased() {
                originKey = item.url.port.map { "\(host):\($0)" } ?? host
            } else {
                originKey = item.url.absoluteString
            }
            let resolvedIcon: String?
            if let cached = iconByOrigin[originKey] {
                resolvedIcon = cached
            } else {
                let fetched = icon(item.url)
                iconByOrigin[originKey] = fetched
                resolvedIcon = fetched
            }
            result.append(AgentPaneOmnibar.Page(
                url: item.url.absoluteString,
                title: item.title,
                icon: resolvedIcon,
                visits: item.visits,
                typed: item.typed,
                frecency: item.frecency,
                bookmarked: item.bookmarked ? true : nil
            ))
        }
        return result
    }

    public static func frecencyScore(visits: Int, typed: Int, lastVisit: Date, now: Date, bookmarked: Bool) -> Int {
        let visitTerm = log2(Double(max(visits, 1)) + 1) * 40
        let typedTerm = log2(Double(max(typed, 0)) + 1) * 140
        let ageDays = max(now.timeIntervalSince(lastVisit), 0) / 86_400
        let recencyTerm = 120 * exp(-ageDays / 14)
        let bookmarkBonus: Double = bookmarked ? 60 : 0
        return Int((visitTerm + typedTerm + recencyTerm + bookmarkBonus).rounded())
    }
}

public nonisolated extension AgentPaneOmnibar {
    /// Encodes a history or bookmark page with its optional frecency metadata for the web bridge.
    static func pageReply(_ page: Page) -> [String: Any] {
        var dict: [String: Any] = ["url": page.url]
        if let title = page.title { dict["title"] = title }
        if let icon = page.icon { dict["icon"] = icon }
        if let visits = page.visits { dict["visits"] = visits }
        if let typed = page.typed { dict["typed"] = typed }
        if let frecency = page.frecency { dict["frecency"] = frecency }
        if let bookmarked = page.bookmarked, bookmarked { dict["bookmarked"] = true }
        return dict
    }

    public struct Page: Codable, Sendable, Equatable {
        public var url: String
        public var title: String?
        /// The page's site favicon as a `data:image/png` URL.
        public var icon: String?
        /// Aggregated visit count for this URL or origin (nil when unknown).
        public var visits: Int?
        /// Direct typed navigations for this URL or origin (nil when unknown).
        public var typed: Int?
        /// Quantized frecency score computed at minute resolution for cache stability.
        public var frecency: Int?
        /// True when the page is saved as a bookmark.
        public var bookmarked: Bool?

        public init(url: String, title: String? = nil, icon: String? = nil, visits: Int? = nil, typed: Int? = nil,
                    frecency: Int? = nil, bookmarked: Bool? = nil) {
            self.url = url
            self.title = title
            self.icon = icon
            self.visits = visits
            self.typed = typed
            self.frecency = frecency
            self.bookmarked = bookmarked
        }
    }
}

public nonisolated extension AgentPaneOpenTab {
    /// The command line a terminal choice types: nil for an empty field, else the text run with a newline.
    /// Text with a line break is refused (`.none`) rather than run as several commands.
    static func terminalCommand(_ text: String) -> String?? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(where: \.isNewline) { return .none }
        return .some(trimmed.isEmpty ? nil : trimmed + "\n")
    }
}

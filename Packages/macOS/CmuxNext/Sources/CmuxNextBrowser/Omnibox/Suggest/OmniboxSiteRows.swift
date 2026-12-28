import Foundation

/// The front page of each site in the history, with the visits of all its pages, so a site completes from its first
/// letters ("x" to x.com) when only its other pages were ever opened. Chrome shortens a match to its host the same way.
///
/// Kept beside the history index and never in it: these rows are not visits, so the recent rows an empty omnibar shows
/// do not have them. Only `https`: an `http` address is shown with its scheme, so typed letters never complete to it.
nonisolated struct OmniboxSiteRows: Sendable {
    private struct Site {
        /// The front page as the site's newest page addresses it (with `www.` when that page has it).
        var front: URL
        /// The site's pages by dedupe key, the front page included when it was visited.
        var pages: [String: OmniboxHistoryRow] = [:]
        var visits = 0
        var lastVisit = Date.distantPast
    }

    /// By the front page's dedupe key.
    private var sites: [String: Site] = [:]
    private(set) var index: OmniboxQuickIndex

    init(cap: Int = OmniboxQuickIndex.defaultCap) {
        index = OmniboxQuickIndex(cap: cap)
    }

    mutating func apply(_ change: OmniboxHistoryChange, now: Date) {
        switch change {
        case .reset(let rows):
            sites = [:]
            for row in rows { _ = add(row) }
            index.reset(sites.keys.compactMap(row(of:)), now: now)
        case .upsert(let rows):
            for key in Set(rows.compactMap { add($0) }) {
                if let row = row(of: key) { index.upsert(row, now: now) }
            }
        case .remove(let urls):
            for (key, front) in forget(urls) {
                if let row = row(of: key) { index.upsert(row, now: now) } else { index.remove(front) }
            }
        }
    }

    /// The site of `url`: its front page and that page's dedupe key.
    private static func site(of url: URL) -> (front: URL, key: String)? {
        guard url.scheme?.lowercased() == "https", var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.host?.isEmpty == false else { return nil }
        (parts.user, parts.password, parts.path, parts.query, parts.fragment) = (nil, nil, "/", nil, nil)
        return parts.url.map { ($0, BrowserHistoryRanker.dedupeKey(for: $0)) }
    }

    private mutating func add(_ row: OmniboxHistoryRow) -> String? {
        // A search is not a visit to the search engine's site.
        guard !BrowserSearchEngine.isResultsPage(row.url), let (front, key) = Self.site(of: row.url) else { return nil }
        var site = sites.removeValue(forKey: key) ?? Site(front: front)
        let old = site.pages.updateValue(row, forKey: BrowserHistoryRanker.dedupeKey(for: row.url))
        site.visits += row.visitCount - (old?.visitCount ?? 0)
        if row.lastVisit >= site.lastVisit { (site.front, site.lastVisit) = (front, row.lastVisit) }
        sites[key] = site
        return key
    }

    /// Takes the pages at `urls` out and answers the sites that changed. A front page takes its whole site out until a
    /// page of it is visited again: the person deleted the row this index offered.
    private mutating func forget(_ urls: [URL]) -> [String: URL] {
        var changed: [String: URL] = [:]
        for url in urls {
            guard let (front, key) = Self.site(of: url), sites[key] != nil else { continue }
            let page = BrowserHistoryRanker.dedupeKey(for: url)
            if page == key { sites[key] = nil } else { sites[key]?.pages[page] = nil }
            changed[key] = front
        }
        for key in changed.keys {
            guard let pages = sites[key]?.pages.values, let newest = pages.max(by: { $0.lastVisit < $1.lastVisit }) else {
                sites[key] = nil
                continue
            }
            sites[key]?.visits = pages.reduce(0) { $0 + $1.visitCount }
            sites[key]?.lastVisit = newest.lastVisit
        }
        return changed
    }

    /// The front page's row, or nil when the history index holds the same one: no other page of the site was visited.
    private func row(of key: String) -> OmniboxHistoryRow? {
        guard let site = sites[key] else { return nil }
        let own = site.pages[key]
        guard site.pages.count > (own == nil ? 0 : 1) else { return nil }
        return OmniboxHistoryRow(url: own?.url ?? site.front, title: own?.title, visitCount: site.visits,
                                 typedCount: own?.typedCount ?? 0, lastVisit: site.lastVisit)
    }
}

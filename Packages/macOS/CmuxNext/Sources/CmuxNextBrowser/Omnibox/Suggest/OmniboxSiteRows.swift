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
        /// A page was taken out, so `front` and `lastVisit` may still be that page's.
        var lostPage = false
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
            for key in Array(sites.keys) { settle(key) }
            index.reset(sites.keys.compactMap(row(of:)), now: now)
        case .upsert(let rows):
            reindex(rows.compactMap { add($0) }, now: now)
        case .remove(let urls):
            reindex(urls.compactMap { forget($0) }, now: now)
        }
    }

    /// The dedupe keys of the site and the page `url` names, and the site's front page. The history keeps the `http` and
    /// `https` addresses of a page as one entry, so both name the same page here.
    private static func place(of url: URL) -> (site: String, page: String, front: URL)? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.host?.isEmpty == false else { return nil }
        (parts.scheme, parts.user, parts.password, parts.path, parts.query, parts.fragment) = ("https", nil, nil, "/", nil, nil)
        return parts.url.map { (BrowserHistoryRanker.dedupeKey(for: $0), BrowserHistoryRanker.dedupeKey(for: url), $0) }
    }

    /// Takes in `row` and answers the front page of the site it changed. An `http` address takes the page out.
    private mutating func add(_ row: OmniboxHistoryRow) -> URL? {
        // A search is not a visit to the search engine's site.
        guard !BrowserSearchEngine.isResultsPage(row.url), let (key, page, front) = Self.place(of: row.url) else { return nil }
        guard row.url.scheme?.lowercased() == "https" else { return drop(page, of: key) ? front : nil }
        var site = sites.removeValue(forKey: key) ?? Site(front: front)
        let old = site.pages.updateValue(row, forKey: page)
        site.visits += row.visitCount - (old?.visitCount ?? 0)
        if row.lastVisit >= site.lastVisit { (site.front, site.lastVisit) = (front, row.lastVisit) }
        sites[key] = site
        return front
    }

    /// Takes the page at `url` out and answers the front page of its site. A front page takes its whole site out until
    /// a page of it is visited again: the person deleted the row this index offered.
    private mutating func forget(_ url: URL) -> URL? {
        guard let (key, page, front) = Self.place(of: url) else { return nil }
        if page == key { return sites.removeValue(forKey: key) == nil ? nil : front }
        return drop(page, of: key) ? front : nil
    }

    /// Takes one page out of a site; `settle` does the rest once per change. Whether the site had it.
    private mutating func drop(_ page: String, of key: String) -> Bool {
        guard let old = sites[key]?.pages.removeValue(forKey: page) else { return false }
        sites[key]?.visits -= old.visitCount
        sites[key]?.lostPage = true
        return true
    }

    /// After a change took pages out of a site: its newest page left, found in one pass, or no site without one.
    private mutating func settle(_ key: String) {
        guard var site = sites[key], site.lostPage else { return }
        guard let newest = site.pages.values.max(by: { $0.lastVisit < $1.lastVisit }), let place = Self.place(of: newest.url) else {
            sites[key] = nil
            return
        }
        (site.front, site.lastVisit, site.lostPage) = (place.front, newest.lastVisit, false)
        sites[key] = site
    }

    private mutating func reindex(_ fronts: [URL], now: Date) {
        for front in Set(fronts) {
            let key = BrowserHistoryRanker.dedupeKey(for: front)
            settle(key)
            if let row = row(of: key) { index.upsert(row, now: now) } else { index.remove(front) }
        }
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

import Foundation

/// The rows of a Back or Forward menu, as Chrome 156's `BackForwardMenuModel` picks them: the nearest entries, at
/// most 12; when those fill the menu and the list goes on, up to 5 "chapter stops" (the next entry on each other
/// site further away). Offsets count from the current entry (negative: back).
nonisolated struct BackForwardMenuRows {
    /// Chrome's `kMaxHistoryItems`.
    static let limit = 12
    /// Chrome's `kMaxChapterStops`.
    static let chapterStopLimit = 5

    var history: [(offset: Int, entry: BrowserNavigationEntry)]
    var chapters: [(offset: Int, entry: BrowserNavigationEntry)] = []

    init(_ list: BrowserNavigationList, forward: Bool, sameSite: (URL?, URL?) -> Bool = BackForwardMenuRows.sameSite) {
        history = Array((forward ? list.forward : list.back).prefix(Self.limit))
        guard history.count == Self.limit else { return }
        var index = list.current + (forward ? Self.limit : -Self.limit)
        while chapters.count < Self.chapterStopLimit,
              let stop = Self.nextChapterStop(in: list.entries, from: index, forward: forward, sameSite: sameSite) {
            chapters.append((offset: stop - list.current, entry: list.entries[stop]))
            index = stop
        }
    }

    /// Chrome's `GetIndexOfNextChapterStop`: back, the nearest earlier entry on another site than `start`'s; forward,
    /// the last entry of the run of the site of the entry after `start`.
    private static func nextChapterStop(in entries: [BrowserNavigationEntry], from start: Int, forward: Bool,
                                        sameSite: (URL?, URL?) -> Bool) -> Int? {
        let start = forward ? start + 1 : start
        guard entries.indices.contains(start) else { return nil }
        let url = entries[start].url
        if forward {
            var index = start + 1
            while index < entries.count {
                if !sameSite(url, entries[index].url) { return index - 1 }
                index += 1
            }
            return entries.count - 1
        }
        var index = start
        while index > 0 {
            if !sameSite(url, entries[index - 1].url) { return index - 1 }
            index -= 1
        }
        return nil
    }

    /// The bundled public suffix list, read the first time a full menu looks for chapter stops.
    private static let publicSuffixes = PublicSuffixList.bundled()

    /// Chrome's `SameDomainOrHost`: the same registrable domain, else the same host.
    static func sameSite(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let left = lhs?.host()?.lowercased(), let right = rhs?.host()?.lowercased() else { return lhs?.host() == rhs?.host() }
        if left == right { return true }
        guard let list = publicSuffixes, let site = list.registrableDomain(of: left) else { return false }
        return site == list.registrableDomain(of: right)
    }
}

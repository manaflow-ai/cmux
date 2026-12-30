/// The pages a hover restored from hibernation, oldest first (plans/cmux-next/hover-preload-DESIGN.md).
/// Pure: `BrowserHibernation` reports each restore, load end, show, close and discard. At most
/// `HoverWakeBudget.inFlight` live at once: a newer intent retires the oldest (Chrome's hover
/// prerenders, first in first out). A restore counts as in flight until its load ends.
package nonisolated struct HoverRestores: Equatable, Sendable {
    /// Oldest first.
    package private(set) var pages: [String] = []
    private var pageSet: Set<String> = []
    package private(set) var loading: Set<String> = []

    package init() {}

    package func contains(_ key: String) -> Bool { pageSet.contains(key) }

    package mutating func restored(_ key: String) {
        guard pageSet.insert(key).inserted else { return }
        pages.append(key)
        loading.insert(key)
    }

    package mutating func loaded(_ key: String) { loading.remove(key) }

    /// No longer a hover restore to send back (shown, closed, discarded, or kept by its own page).
    package mutating func drop(_ key: String) {
        if pageSet.remove(key) != nil {
            pages.removeAll { $0 == key }
        }
        loading.remove(key)
    }

    /// Whether hover restore `key` may be discarded now that its grace ended; when not (`mayDiscard` false),
    /// it leaves the list and the normal policy decides, so no replan probes it again.
    package mutating func graceEnded(_ key: String, mayDiscard: Bool) -> Bool {
        guard contains(key) else { return false }
        if !mayDiscard { drop(key) }
        return mayDiscard
    }

    /// The oldest pages not in `keeping` beyond `room`, to discard now; they stop counting as in flight.
    package mutating func retire(keeping: Set<String>, room: Int) -> [String] {
        let allowed = max(0, room)
        var olderCount = 0
        for page in pages where !keeping.contains(page) { olderCount += 1 }
        let dropCount = olderCount - allowed
        guard dropCount > 0 else { return [] }
        var retired: [String] = []
        retired.reserveCapacity(dropCount)
        for page in pages where !keeping.contains(page) {
            retired.append(page)
            loading.remove(page)
            if retired.count == dropCount { break }
        }
        return retired
    }

    /// Restores still loading, not counting `keys`.
    package func loading(excluding keys: some Sequence<String>) -> Int {
        guard !loading.isEmpty else { return 0 }
        var excluded = 0
        var seen: Set<String> = []
        for key in keys where loading.contains(key) {
            if seen.insert(key).inserted { excluded += 1 }
        }
        return loading.count - excluded
    }
}

#if os(iOS)
import Foundation

/// The pages `NativeBrowserTabs` shows on this iPhone, by tab key, with the keys that changed
/// since the last write took them: a write names only those rows (`NativeBrowserTabsDisk`).
struct BrowserTabPages {
    private(set) var all: [String: NativeBrowserTabs.Entry]
    private(set) var changed: Set<String> = []

    init(_ all: [String: NativeBrowserTabs.Entry]) { self.all = all }

    subscript(key: String) -> NativeBrowserTabs.Entry? {
        get { all[key] }
        set {
            guard all[key] != newValue else { return }
            all[key] = newValue
            changed.insert(key)
        }
    }

    @discardableResult
    mutating func removeValue(forKey key: String) -> NativeBrowserTabs.Entry? {
        guard let gone = all.removeValue(forKey: key) else { return nil }
        changed.insert(key)
        return gone
    }

    mutating func takeChanged() -> Set<String> {
        defer { changed = [] }
        return changed
    }

    mutating func setChanged(_ keys: [String]) { changed.formUnion(keys) }
    mutating func setAllChanged() { changed.formUnion(all.keys) }
}

/// The tabs whose first placement was decided (or that were already open when this iPhone first
/// saw their Mac): the rule never moves them again. Each with the turn it was last listed or
/// decided in: past `cap`, the ones not seen for longest go.
///
/// They went oldest first at 2,000, which is 1,000 tabs (a tab is kept under its tab id and under
/// its resource id). A Mac with more open browser tabs than that had tabs dropped that were still
/// open, and each was placed again the next time it was listed, which dropped another: no end to
/// it, and a write of the whole list each time (`NativeBrowserTabsDisk`). A tab a Mac still lists
/// is seen at each list, so it is the last to go.
struct PlacedBrowserTabs {
    private(set) var seen: [String: UInt64]
    /// The keys whose row changed since the last write took them (their turn, or they went).
    private(set) var changed: Set<String> = []
    private var turn: UInt64
    /// The turn this launch began at: a tab seen at or before it was not seen in this launch yet.
    private let loadedTurn: UInt64
    let cap: Int

    init(_ seen: [String: UInt64], cap: Int) {
        let last = seen.values.max() ?? 0
        self.seen = seen
        self.cap = cap
        turn = last
        loadedTurn = last
    }

    func contains(_ key: String) -> Bool { seen[key] != nil }

    mutating func mark(_ key: String) {
        turn += 1
        seen[key] = turn
        changed.insert(key)
        guard seen.count > cap else { return }
        // A tenth at a time, so a full list is sorted once per that many new tabs.
        let gone = seen.sorted { $0.value < $1.value }.prefix(seen.count - cap + cap / 10)
        for (key, _) in gone {
            seen[key] = nil
            changed.insert(key)
        }
    }

    /// Whether `key` was placed, noting that a Mac lists it now: it is not the one to go.
    ///
    /// The turn is this run's: a Mac that lists 3,000 tabs it listed before writes nothing. Past
    /// half the cap, where the order may decide who goes at a later launch, a tab's first sight in
    /// a launch is written once.
    mutating func stillPlaced(_ key: String) -> Bool {
        guard let last = seen[key] else { return false }
        turn += 1
        seen[key] = turn
        if last <= loadedTurn, seen.count > cap / 2 { changed.insert(key) }
        return true
    }

    /// A placed tab's key changed (a new workspace's placeholder tab became the Mac's real tab).
    mutating func move(_ key: String, to next: String) {
        guard let last = seen.removeValue(forKey: key) else { return }
        seen[next] = last
        changed.formUnion([key, next])
    }

    mutating func takeChanged() -> Set<String> {
        defer { changed = [] }
        return changed
    }

    mutating func setChanged(_ keys: [String]) { changed.formUnion(keys) }
    mutating func setAllChanged() { changed.formUnion(seen.keys) }
}
#endif

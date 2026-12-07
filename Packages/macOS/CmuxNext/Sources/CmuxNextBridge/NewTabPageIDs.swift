public import CmuxNextCompat

/// The tabs showing the New Tab page, for observers (the tab strip), keyed
/// (`ObservedMap`): `contains(key)` observes tab `key` only, so opening or
/// closing one New Tab page re-maps only the strip that shows it. A sidebar row shows such a tab as "New Tab":
/// the one write names the tab that became a page or stopped being one (``rows``).
@MainActor
public final class NewTabPageIDs {
    private let pages = ObservedMap<String, Bool>()

    /// Where a page made or closed says whose sidebar row changed.
    public let rows: WorkspaceRowChanges

    public init(rows: WorkspaceRowChanges) { self.rows = rows }

    #if DEBUG
    /// Page ids whose row changes nobody hears (tests).
    public convenience init() { self.init(rows: WorkspaceRowChanges()) }
    #endif

    /// Makes `ids` the page tabs; writes only the keys that change. The machine-qualified form
    /// keeps two daemons' reused tab ids independent while the legacy overload remains for callers
    /// that truly have no machine identity. Each reads every page tab: a caller that knows the one
    /// tab that changed says so (``set(_:machine:page:)``).
    public func set(_ ids: Set<String>) { replace(ids) }

    public func set(_ ids: [(machine: String, key: String)]) {
        replace(Set(ids.map { Self.encode(machine: $0.machine, key: $0.key) }))
    }

    /// Tab `key` of `machine` shows the New Tab page from now (`page`), or no longer does.
    public func set(_ key: String, machine: String, page: Bool) {
        write(Self.encode(machine: machine, key: key), page: page)
    }

    private func replace(_ encoded: Set<String>) {
        rows.batch {
            for key in pages.keys where !encoded.contains(key) { write(key, page: false) }
            for key in encoded { write(key, page: true) }
        }
    }

    /// The one write: a key that comes or goes is written and its tab named; one that stays as it is writes nothing.
    private func write(_ encoded: String, page: Bool) {
        guard (pages[encoded] == true) != page else { return }
        pages[encoded] = page ? true : nil
        rows.changed(tab: Self.key(encoded))
    }

    /// Tab `key` of `machine` shows the page now (`shown`), or stopped: one key written, however many pages there are.
    public func set(machine: String, key: String, shown: Bool) {
        pages[Self.encode(machine: machine, key: key)] = shown ? true : nil
    }

    public func contains(_ key: String) -> Bool {
        let matches = pages.keys.filter { Self.key($0) == key }
        return matches.count == 1 && pages[matches[0]] == true
    }

    public func contains(_ key: String, machine: String?) -> Bool {
        guard let machine else { return contains(key) }
        return pages[Self.encode(machine: machine, key: key)] == true
    }

    /// Every page tab (observes the set, not each key).
    public var ids: Set<String> { Set(pages.keys.map(Self.key)) }

    /// Page ids owned by one daemon, without collapsing an id reused on another machine.
    public func ids(machine: String) -> Set<String> {
        Set(pages.keys.compactMap { encoded in
            guard encoded.hasPrefix("\u{1f}\(machine)\u{1f}") else { return nil }
            return Self.key(encoded)
        })
    }

    private static func encode(machine: String, key: String) -> String { "\u{1f}\(machine)\u{1f}\(key)" }
    private static func key(_ encoded: String) -> String {
        guard encoded.first == "\u{1f}", let split = encoded.dropFirst().firstIndex(of: "\u{1f}") else { return encoded }
        return String(encoded[encoded.index(after: split)...])
    }
}

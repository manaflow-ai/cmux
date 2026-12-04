import CmuxNextCompat

/// The tabs showing the New Tab page, for observers (the tab strip), keyed
/// (`ObservedMap`): `contains(key)` observes tab `key` only, so opening or
/// closing one New Tab page re-maps only the strip that shows it.
@MainActor
public final class NewTabPageIDs {
    private let pages = ObservedMap<String, Bool>()
    /// By bare tab id (the machine left out): true while exactly one page tab has that id, false while several
    /// machines' do. What ``contains(_:)`` reads: that id's entry only. It read every key, so each New Tab page opened
    /// or closed on any machine woke every reader that knew no machine (each sidebar row's New Tab test).
    private let unique = ObservedMap<String, Bool>()
    /// The keys in `pages` and how many of them each bare id has, unobserved: what `set` compares against.
    private var present: Set<String> = []
    private var counts: [String: Int] = [:]

    public init() {}

    /// Makes `ids` the page tabs; writes only the keys that change. The machine-qualified form
    /// keeps two daemons' reused tab ids independent while the legacy overload remains for callers
    /// that truly have no machine identity.
    public func set(_ ids: Set<String>) { apply(ids) }

    public func set(_ ids: [(machine: String, key: String)]) {
        apply(Set(ids.map { Self.encode(machine: $0.machine, key: $0.key) }))
    }

    private func apply(_ keys: Set<String>) {
        for key in present where !keys.contains(key) {
            pages[key] = nil
            count(Self.key(key), by: -1)
        }
        for key in keys where !present.contains(key) {
            pages[key] = true
            count(Self.key(key), by: 1)
        }
        present = keys
    }

    private func count(_ id: String, by delta: Int) {
        let next = (counts[id] ?? 0) + delta
        counts[id] = next > 0 ? next : nil
        unique[id] = next > 0 ? next == 1 : nil
    }

    public func contains(_ key: String) -> Bool { unique[key] == true }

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

/// How many workspaces a window keeps parked (mounted, paused) after it showed them (issue 26046):
/// past ``capacity`` the least recently parked one leaves (as under critical pressure) and mounts
/// again when shown. 8 keeps recent switches warm while capping parked view/layer/observer overhead.
public struct ParkedWorkspaceBudget: Hashable, Sendable {
    public var capacity: Int

    public init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    public static let standard = ParkedWorkspaceBudget(capacity: 8)

    /// The parked workspaces to tear down, least recently parked first: all but the `capacity` most
    /// recent, never one in `kept` (the one under a top page, the ones on screen beside the shown one).
    public func evictions(parked: [(id: String, serial: UInt64)], kept: Set<String>) -> [String] {
        let over = parked.count - capacity
        guard over > 0 else { return [] }
        return parked.filter { !kept.contains($0.id) }.sorted { $0.serial < $1.serial }.prefix(over).map(\.id)
    }

    /// The parked workspaces to tear down once `parkedNow` parked, from each parked id's park serial: past ``capacity``
    /// the least recently parked leave (``evictions(parked:kept:)``), never `parkedNow` or one that `keeps`; `leaving`
    /// (the workspace about to show, taken out next) neither counts nor leaves.
    public func evictions(parked: [String: UInt64], parkedNow: String, leaving: String?, keeps: (String) -> Bool) -> [String] {
        let entries = parked.compactMap { $0.key == leaving ? nil : (id: $0.key, serial: $0.value) }
        guard entries.count > capacity else { return [] }
        return evictions(parked: entries, kept: Set(parked.keys.filter(keeps)).union([parkedNow]))
    }
}

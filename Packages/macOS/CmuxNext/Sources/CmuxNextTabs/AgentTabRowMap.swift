public import CmuxNextCompat

/// Agent tab state a sidebar row reads, whose every write names its tab.
///
/// The ``AgentTabMap`` inside is private and ``write(_:_:)`` is the one place that changes it: it writes the key,
/// compares what was there with what is there now (`differs`), and only then says
/// ``WorkspaceRowChanges/changed(tab:)`` for the key's tab id. So a write costs its own key, never a walk of the
/// map; a write that changes nothing a row reads says nothing; a tab that moves from one key to another names both;
/// and no caller can write past the report: the owner cannot assign the whole map.
///
/// What a row reads decides `differs`: ``init(presence:marking:also:)`` for a map a row asks only "does this tab
/// have an entry", ``init(values:)`` for one whose value the row reads.
public final class AgentTabRowMap<Value> {
    private var map: AgentTabMap<Value>
    private let rows: WorkspaceRowChanges
    private let differs: (Value?, Value?) -> Bool
    private let also: ((AgentTabKey, Value?) -> Void)?
    /// How many keys were written and compared: one a write, whatever the map holds (tests).
    public private(set) var writes = 0

    private init(rows: WorkspaceRowChanges, marking marks: ((Value) -> Bool)?, differs: @escaping (Value?, Value?) -> Bool,
                 also: ((AgentTabKey, Value?) -> Void)?) {
        (map, self.rows, self.differs, self.also) = (AgentTabMap(marking: marks), rows, differs, also)
    }

    /// A map a row reads only for whether a tab has an entry: a write that replaces an entry says nothing.
    /// `marking`: as ``AgentTabMap/init(marking:)``. `also`: told the key and its value now, when an entry came or
    /// went (a second index the owner keeps of the same keys).
    public convenience init(presence rows: WorkspaceRowChanges, marking marks: ((Value) -> Bool)? = nil,
                            also: ((AgentTabKey, Value?) -> Void)? = nil) {
        self.init(rows: rows, marking: marks, differs: { ($0 == nil) != ($1 == nil) }, also: also)
    }

    /// A map whose values a row reads: a write of an equal value says nothing.
    public convenience init(values rows: WorkspaceRowChanges) where Value: Equatable {
        self.init(rows: rows, marking: nil, differs: { $0 != $1 }, also: nil)
    }

    // A main-actor generic class needs a nonisolated deinit while the package targets macOS 14 (see `ObservedMap`).
    nonisolated deinit {}

    public subscript(_ key: AgentTabKey) -> Value? {
        get { map[key] }
        set { write(key, newValue) }
    }

    @discardableResult
    public func removeValue(forKey key: AgentTabKey) -> Value? { write(key, nil) }

    /// The one write: `key` gets `value` (nil: its entry goes). Returns what it had.
    @discardableResult
    private func write(_ key: AgentTabKey, _ value: Value?) -> Value? {
        writes += 1
        let old = map[key]
        guard old != nil || value != nil else { return nil }
        map[key] = value
        if differs(old, value) { rows.changed(tab: key.key); also?(key, value) }
        return old
    }

    /// ``AgentTabMap/firstMarked(first:take:where:)``; a taken value's tab is named as any removed one.
    public func firstMarked(first: String? = nil, take: Bool = false, where wanted: (AgentTabKey, Value) -> Bool) -> AgentTabMap<Value>.Element? {
        guard let found = map.firstMarked(first: first, where: wanted) else { return nil } // drops stale marks only: no value changes
        if take { write(found.key, nil) }
        return found
    }

    // MARK: Reads

    /// Every entry, to read (a copy: a write to it reaches nothing).
    public var all: AgentTabMap<Value> { map }
    public var isEmpty: Bool { map.isEmpty }
    public var count: Int { map.count }
    public var keys: [AgentTabKey] { map.keys }
    public var values: [Value] { map.values }
    public var entries: [(key: AgentTabKey, value: Value)] { map.entries }
    public var marked: Set<AgentTabKey> { map.marked }
    public var unambiguousIDs: [String: Value] { map.unambiguousIDs }
    public func keys(ofTab key: String) -> [AgentTabKey] { map.keys(ofTab: key) }
    public func onlyKey(ofTab key: String) -> AgentTabKey? { map.onlyKey(ofTab: key) }
    public func hasKey(answering key: String, aliases: AgentTabRowMap<String>) -> Bool { map.hasKey(answering: key, aliases: aliases.map) }
}

/// A map of aliases (``AgentTabMap`` of `String`).
extension AgentTabRowMap where Value == String {
    public func names(_ id: String, where holds: (String) -> Bool) -> Bool { map.names(id, where: holds) }

    /// ``AgentTabMap/removeAliases(of:machine:)``, each removed alias named.
    public func removeAliases(of id: String, machine: String) {
        rows.batch { for key in map.aliasKeys(of: id, machine: machine) { write(key, nil) } }
    }
}

/// A set of tabs a row reads (is this tab in it), as a map with no values.
extension AgentTabRowMap where Value == Void {
    public func contains(_ key: AgentTabKey) -> Bool { map[key] != nil }

    /// Returns whether `key` was new.
    @discardableResult
    public func insert(_ key: AgentTabKey) -> Bool { write(key, ()) == nil }

    /// Returns `key` when it was in the set.
    @discardableResult
    public func remove(_ key: AgentTabKey) -> AgentTabKey? { write(key, nil).map { _ in key } }
}

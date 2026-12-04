/// The identity of an agent tab includes the daemon that lists it. Forked and SSH machines may
/// legitimately reuse a durable tab id, so a bare id is not a complete key for AgentTabs state.
public nonisolated struct AgentTabKey: Hashable, Sendable {
    public let machine: String
    public let key: String

    public init(machine: String, key: String) {
        self.machine = machine
        self.key = key
    }

    /// The launch-wake file predates machine-qualified state. Encode only colliding ids so old
    /// bare keys remain readable while relaunch can distinguish two machines' same chat.
    public func relaunchStorageKey(duplicateIDs: Set<String>) -> String {
        guard !machine.isEmpty, duplicateIDs.contains(key) else { return key }
        return machine + "\u{0}" + key
    }

    public var relaunchKeyCandidates: [String] {
        machine.isEmpty ? [key] : [machine + "\u{0}" + key, key]
    }

    public init(relaunchStorageKey storageKey: String) {
        guard let separator = storageKey.firstIndex(of: "\u{0}"), separator > storageKey.startIndex else {
            self.init(machine: "", key: storageKey)
            return
        }
        self.init(machine: String(storageKey[..<separator]), key: String(storageKey[storageKey.index(after: separator)...]))
    }
}

/// AgentTabs state keyed by machine and tab id. It has no bare-id access: a tab id alone names
/// no tab once two machines list the same one, so every read and write says which machine.
public struct AgentTabMap<Value>: Sequence {
    private var storage: [AgentTabKey: Value] = [:]
    /// The machines that hold each tab id: "which machines have this id" (`keys(ofTab:)`) is asked on
    /// every key press and tab draw with an id alone, so it reads this, never every key.
    private var machines: [String: Set<String>] = [:]
    /// Which values the map lists in ``marked`` (nil: none). Asked when a value is written, never later.
    private let marks: ((Value) -> Bool)?
    /// The keys whose value `marks` took when it was written: a caller that looks for the few values of one kind
    /// (the New Tab pages among every chat's page view) reads these, never every key. The map's two writes (its
    /// subscript and ``removeValue(forKey:)``) are the only places that keep it, so no caller can leave it stale;
    /// a value that changed its kind after its write leaves at the next ``firstMarked(first:take:where:)``.
    public private(set) var marked: Set<AgentTabKey> = []
    /// The keys of each value, for a value with an identity (``identity``): "which tabs hold this view or this store",
    /// "which aliases name this id" are asked on each tab close and each tab id resolve, and read this, never every key.
    /// The subscript's write and ``removeValue(forKey:)`` are the only places that keep it, as for `machines`.
    private var holders: [AnyHashable: Set<AgentTabKey>] = [:]
    /// A value's identity in ``holders``: a class value's object, a String value itself (an alias's real id); nil for
    /// other kinds of value, which no caller looks up by value.
    private let identity: ((Value) -> AnyHashable?)?
    /// Called by each read that visits every entry (``entries``, ``keys``, ``values``, ``filter(_:)``,
    /// ``unambiguousIDs``), so a test can count the walks that one action makes. Nil in the app.
    public var walked: (() -> Void)?

    public typealias Element = (key: AgentTabKey, value: Value)
    public typealias Iterator = IndexingIterator<[Element]>

    public init(marking marks: ((Value) -> Bool)? = nil) {
        self.marks = marks
        identity = Self.valueIdentity()
    }

    private static func valueIdentity() -> ((Value) -> AnyHashable?)? {
        if Value.self is AnyClass { return { AnyHashable(ObjectIdentifier($0 as AnyObject)) } }
        if Value.self == String.self { return { value in (value as? String).map { AnyHashable($0) } } }
        return nil
    }

    public var isEmpty: Bool { storage.isEmpty }
    public var count: Int { storage.count }
    public var keys: [AgentTabKey] { walked?(); return Array(storage.keys) }
    public var values: [Value] { walked?(); return Array(storage.values) }
    public var entries: [(key: AgentTabKey, value: Value)] { walked?(); return storage.map { (key: $0.key, value: $0.value) } }
    public static func duplicateIDs(_ keys: [AgentTabKey]) -> Set<String> {
        // Distinct machines only: one tab listed twice (its page and its tree's row) is not a duplicate.
        var counts: [String: Int] = [:]
        Set(keys).forEach { counts[$0.key, default: 0] += 1 }
        return Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
    }
    public func relaunchEntries(_ duplicateIDs: Set<String>) -> [String: Value] {
        entries.reduce(into: [String: Value]()) { $0[$1.key.relaunchStorageKey(duplicateIDs: duplicateIDs)] = $1.value }
    }
    public func makeIterator() -> Iterator { entries.makeIterator() }

    public subscript(_ key: AgentTabKey) -> Value? {
        get { storage[key] }
        set {
            if let newValue {
                let old = storage.updateValue(newValue, forKey: key)
                if old == nil { machines[key.key, default: []].insert(key.machine) }
                if let marks { if marks(newValue) { marked.insert(key) } else { marked.remove(key) } }
                if let identity, let now = identity(newValue) {
                    let was = old.flatMap(identity)
                    if was != now {
                        if let was { unhold(key, was) }
                        holders[now, default: []].insert(key)
                    }
                    assert(holders.count <= storage.count, "a value index entry outlived every key that held it")
                }
            } else {
                _ = removeValue(forKey: key)
            }
        }
    }

    /// The keys of tab id `key` on every machine that has one.
    public func keys(ofTab key: String) -> [AgentTabKey] { machines[key]?.map { AgentTabKey(machine: $0, key: key) } ?? [] }

    /// Whether a key here can be what an `aliases` resolution of `key` lands on: its own key, the alias `key` has on
    /// that key's machine, a key whose alias is `key`, or the machine-less key `key`'s only alias names. Each case is
    /// an index read (the id index here, the alias map's id and value indexes): a workspace hibernation pass asks this
    /// for every tab of every workspace, and a tab no entry answers to (a terminal, a browser tab) must be answered
    /// without the walk of every listed chat that `AgentTabStore.tabKey` does (3-4.6 s main-thread hangs; hang files
    /// 2026-11-09), and without a walk of every key here either. O(machines of `key` + aliases of `key`).
    public func hasKey(answering key: String, aliases: AgentTabMap<String>) -> Bool {
        if machines[key] != nil { return true }
        for alias in aliases.keys(ofTab: key) {
            if let real = aliases[alias], storage[AgentTabKey(machine: alias.machine, key: real)] != nil { return true }
        }
        if aliases.keys(naming: key).contains(where: { storage[$0] != nil }) { return true }
        let target = aliases.onlyKey(ofTab: key).flatMap { aliases[$0] } ?? key
        return storage[AgentTabKey(machine: "", key: target)] != nil
    }

    /// The values by tab id of the ids exactly one machine has (an id two machines share names neither).
    public var unambiguousIDs: [String: Value] {
        walked?()
        let shared = Self.duplicateIDs(Array(storage.keys))
        return storage.reduce(into: [:]) { if !shared.contains($1.key.key) { $0[$1.key.key] = $1.value } }
    }

    /// The one key of tab id `key`; nil when no machine or more than one has it.
    public func onlyKey(ofTab key: String) -> AgentTabKey? {
        guard let holders = machines[key], holders.count == 1, let machine = holders.first else { return nil }
        return AgentTabKey(machine: machine, key: key)
    }

    public mutating func removeValue(forKey key: AgentTabKey) -> Value? {
        guard let value = storage.removeValue(forKey: key) else { return nil }
        machines[key.key]?.remove(key.machine)
        if machines[key.key]?.isEmpty == true { machines[key.key] = nil }
        marked.remove(key)
        if let identity, let was = identity(value) { unhold(key, was) }
        return value
    }

    private mutating func unhold(_ key: AgentTabKey, _ value: AnyHashable) {
        holders[value]?.remove(key)
        if holders[value]?.isEmpty == true { holders[value] = nil }
    }

    /// A marked value that `wanted` takes, with its key; nil when there is none. `take` removes it from the map.
    /// A marked key whose value `marks` no longer takes (a New Tab page that became a chat) leaves the marks here,
    /// so they stay few: that is the one change a call with no `take` makes. `first`: the tab id whose marked keys
    /// the walk tries before each other key. The marks are a set, and the walk of a set has an order that changes
    /// from run to run: a caller that has one value which it wants before the others (the page view of the tab that
    /// a pane leaves, before a page view of another pane) names it here.
    public mutating func firstMarked(first: String? = nil, take: Bool = false, where wanted: (AgentTabKey, Value) -> Bool) -> Element? {
        for key in marked.filter({ $0.key == first }).map({ $0 }) + marked.filter({ $0.key != first }) {
            guard let value = storage[key], marks?(value) == true else {
                marked.remove(key)
                continue
            }
            guard wanted(key, value) else { continue }
            if take { _ = removeValue(forKey: key) }
            return (key: key, value: value)
        }
        return nil
    }

    public func filter(_ isIncluded: ((key: AgentTabKey, value: Value)) throws -> Bool) rethrows -> AgentTabMap<Value> {
        walked?()
        var result = AgentTabMap<Value>(marking: marks)
        for (key, value) in storage where try isIncluded((key: key, value: value)) { result[key] = value }
        return result
    }
}

/// A map of class values (the views, the stores) looked up by the object.
extension AgentTabMap where Value: AnyObject {
    /// The keys whose value is the object `id` names. O(1); a value under two keys gives both.
    public func keys(holding id: ObjectIdentifier) -> Set<AgentTabKey> { holders[AnyHashable(id)] ?? [] }
}

/// A map of aliases: each key is a tab id that names the tab id in its value (a provisional id and the store's id).
extension AgentTabMap where Value == String {
    /// The keys whose alias names tab id `id` (the provisional ids that `id` replaced). O(1).
    public func keys(naming id: String) -> Set<AgentTabKey> { holders[AnyHashable(id)] ?? [] }

    /// Whether `holds` takes tab id `id` or an id here that names it. A caller that asks by a tab's stored id (is a
    /// pane drawing it?) also asks by the provisional id that the pane may still use.
    public func names(_ id: String, where holds: (String) -> Bool) -> Bool {
        holds(id) || keys(naming: id).contains { holds($0.key) }
    }

    /// Removes each alias of `machine`, or of no machine, that names tab id `id` or that is `id`'s own. Reads the
    /// aliases that name `id` and the keys of `id`, never every alias: each tab close asks this.
    public mutating func removeAliases(of id: String, machine: String) {
        for key in keys(naming: id).union(keys(ofTab: id)) where key.machine == machine || key.machine.isEmpty {
            _ = removeValue(forKey: key)
        }
    }
}

private extension Collection where Element: Hashable {
    func unique() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

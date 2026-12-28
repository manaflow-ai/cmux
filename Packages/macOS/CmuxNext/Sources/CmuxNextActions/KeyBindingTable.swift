/// One keybinding: a key sequence that runs an action with arguments while
/// its `when` clause holds (plans/cmux-next/keybindings.md section 4).
public nonisolated struct KeyBinding: Hashable, Sendable {
    /// Where the entry comes from. Later sources take precedence
    /// (GHOSTTY-CONFIG, plans/cmux-next/ghostty-config.md "Keybinds").
    public enum Source: Int, Comparable, Sendable, CaseIterable {
        /// A Ghostty keybind as an app-wide fallback: every routed keybind
        /// of the loaded Ghostty config, below every cmux entry.
        case ghosttyFallback = 0
        case `default` = 1
        case app = 2
        /// A keybind the user's Ghostty config changed (it differs from
        /// Ghostty's default), above cmux's defaults in every surface.
        case ghostty = 3
        case user = 4

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        public var name: String {
            switch self {
            case .ghosttyFallback: "ghostty-fallback"
            case .default: "default"
            case .app: "app"
            case .ghostty: "ghostty"
            case .user: "user"
            }
        }

        /// The entry comes from the Ghostty config.
        public var isGhostty: Bool { self == .ghostty || self == .ghosttyFallback }
    }

    /// One to ``KeyBindingTable/maxSequenceLength`` keys.
    public var keys: [Shortcut]
    public var command: ActionID
    /// The digit of a numbered family (`⌘1…9`): the action's first argument.
    public var argument: String?
    /// Typed arguments for the action.
    public var arguments: [String: ActionValue]
    /// Nil: always.
    public var when: WhenClause?
    public var source: Source

    public init(keys: [Shortcut], command: ActionID, argument: String? = nil, arguments: [String: ActionValue] = [:],
                when: WhenClause? = nil, source: Source = .default) {
        self.keys = keys
        self.command = command
        self.argument = argument
        self.arguments = arguments
        self.when = when
        self.source = source
    }

    public func applies(in context: KeyContext) -> Bool { when?.evaluate(context) ?? true }
}

/// The ordered binding table: Ghostty fallbacks, defaults, app entries,
/// the user's Ghostty keybinds, then user entries; the last entry
/// that matches the keys, whose `when` holds and whose action can run, wins.
/// Pure: the caller supplies the context keys and whether an action can run
/// now.
public nonisolated struct KeyBindingTable: Sendable {
    public static let maxSequenceLength = 4

    /// In precedence order: a later entry wins over an earlier one.
    public let entries: [KeyBinding]
    /// Default and app entries that user removals took out (the editor
    /// lists them so a person can reset them); never resolved.
    public let removed: [KeyBinding]
    /// Default entries on keys the user's Ghostty config claims (a terminal
    /// action or `unbind`); listed with their source, never resolved.
    public let claimedByGhostty: [KeyBinding]
    /// Entry indexes by first key, ascending.
    private let byFirstKey: [Shortcut: [Int]]

    public init(_ entries: [KeyBinding], removed: [KeyBinding] = [], claimedByGhostty: [KeyBinding] = []) {
        self.entries = entries
        self.removed = removed
        self.claimedByGhostty = claimedByGhostty
        var index: [Shortcut: [Int]] = [:]
        for (offset, entry) in entries.enumerated() {
            guard let first = entry.keys.first, entry.keys.count <= Self.maxSequenceLength else { continue }
            index[first, default: []].append(offset)
        }
        byFirstKey = index
    }

    /// Why an entry won or lost a resolution (`keybinding.resolve`).
    public enum Verdict: String, Sendable {
        case won
        /// Its `when` clause is false here.
        case whenFalse
        /// Its action cannot run now (no handler, disabled, unavailable).
        case notRunnable
        /// A later entry won.
        case shadowed
    }

    public struct Candidate: Hashable, Sendable {
        public var binding: KeyBinding
        public var verdict: Verdict
    }

    public struct Resolution: Sendable {
        public var winner: KeyBinding?
        /// Every entry for exactly these keys, latest first.
        public var candidates: [Candidate]
    }

    /// The entry `keys` runs in `context`, with every candidate's verdict.
    /// `accepts` leaves entries out of the search (they are not candidates).
    public func resolve(_ keys: [Shortcut], in context: KeyContext, isRunnable: (ActionID) -> Bool,
                        accepts: (KeyBinding) -> Bool = { _ in true }) -> Resolution {
        var resolution = Resolution(winner: nil, candidates: [])
        guard let first = keys.first else { return resolution }
        // An entry meant for this context (its `when` holds) that cannot run
        // ends the search: the key never falls through to a less specific
        // entry on the same keys (R88). An entry with no `when` that cannot
        // run lets the search go on, so a disabled general action never eats
        // a key.
        var blocked = false
        for offset in (byFirstKey[first] ?? []).reversed() where entries[offset].keys == keys && accepts(entries[offset]) {
            let entry = entries[offset]
            let verdict: Verdict
            if resolution.winner != nil || blocked {
                verdict = .shadowed
            } else if !entry.applies(in: context) {
                verdict = .whenFalse
            } else if !isRunnable(entry.command) {
                verdict = .notRunnable
                blocked = entry.when != nil
            } else {
                verdict = .won
                resolution.winner = entry
            }
            resolution.candidates.append(Candidate(binding: entry, verdict: verdict))
        }
        return resolution
    }

    /// Fast zero-allocation winner lookup for `prefix + [next]` (stops at first winner or blocking entry).
    func resolveWinner(after prefix: [Shortcut], reading next: Shortcut, in context: KeyContext,
                       isRunnable: (ActionID) -> Bool) -> KeyBinding? {
        let first = prefix.first ?? next
        guard let offsets = byFirstKey[first] else { return nil }
        if prefix.isEmpty {
            for offset in offsets.reversed() {
                let entry = entries[offset]
                guard entry.keys.count == 1 else { continue }
                if !entry.applies(in: context) { continue }
                if !isRunnable(entry.command) {
                    if entry.when != nil { return nil }
                    continue
                }
                return entry
            }
            return nil
        }
        for offset in offsets.reversed() {
            let entry = entries[offset]
            guard Self.keys(entry.keys, matchesPrefix: prefix, then: next) else { continue }
            if !entry.applies(in: context) { continue }
            if !isRunnable(entry.command) {
                if entry.when != nil { return nil }
                continue
            }
            return entry
        }
        return nil
    }

    /// Fast zero-allocation continuation check for `prefix + [next]`.
    func continues(after prefix: [Shortcut], reading next: Shortcut, in context: KeyContext,
                   isRunnable: (ActionID) -> Bool) -> Bool {
        let first = prefix.first ?? next
        guard let offsets = byFirstKey[first] else { return false }
        if prefix.isEmpty {
            for offset in offsets {
                let entry = entries[offset]
                if entry.keys.count > 1 && entry.applies(in: context) && isRunnable(entry.command) { return true }
            }
            return false
        }
        for offset in offsets {
            let entry = entries[offset]
            if Self.keys(entry.keys, strictlyStartsWith: prefix, then: next)
                && entry.applies(in: context) && isRunnable(entry.command) { return true }
        }
        return false
    }

    /// Whether any chord entry starts with `first` and has at least one more key.
    func hasEntries(after first: Shortcut) -> Bool {
        guard let offsets = byFirstKey[first] else { return false }
        for offset in offsets {
            if entries[offset].keys.count > 1 { return true }
        }
        return false
    }

    /// Entries of one layer on the same keys and the same context (`when`)
    /// that run different actions: neither is meant to shadow the other.
    /// An entry with a context over one without is a scope, not a conflict.
    public func conflicts() -> [[KeyBinding]] {
        struct Slot: Hashable {
            var keys: [Shortcut]
            var when: WhenClause?
            var source: KeyBinding.Source
        }
        var slotIndex: [Slot: Int] = [:]
        slotIndex.reserveCapacity(entries.count)
        var groups: [[KeyBinding]] = []
        groups.reserveCapacity(entries.count)
        for entry in entries {
            let slot = Slot(keys: entry.keys, when: entry.when, source: entry.source)
            if let index = slotIndex[slot] {
                groups[index].append(entry)
            } else {
                slotIndex[slot] = groups.count
                groups.append([entry])
            }
        }
        var result: [[KeyBinding]] = []
        for group in groups where group.count > 1 {
            let firstCommand = group[0].command
            if group.dropFirst().contains(where: { $0.command != firstCommand }) {
                result.append(group)
            }
        }
        return result
    }

    /// Whether `prefix` starts a longer entry that could run here: the next
    /// key may complete a chord.
    public func continues(_ prefix: [Shortcut], in context: KeyContext, isRunnable: (ActionID) -> Bool) -> Bool {
        guard let first = prefix.first, let offsets = byFirstKey[first] else { return false }
        for offset in offsets {
            let entry = entries[offset]
            if Self.keys(entry.keys, hasPrefix: prefix) && entry.applies(in: context) && isRunnable(entry.command) {
                return true
            }
        }
        return false
    }

    /// One key that may follow an armed prefix (the which-key overlay).
    public struct NextKey: Hashable, Sendable {
        public var key: Shortcut
        /// The entry the key runs now, else the first entry for exactly
        /// these keys whatever its `when`; nil when the key only leads on.
        public var binding: KeyBinding?
        /// Longer entries continue after this key.
        public var continues: Bool
        /// Pressing the key does something here: it runs an action or arms
        /// a longer chord whose action can run.
        public var isRunnable: Bool
    }

    /// Every key under `prefix`, once, ordered by key: what it runs in
    /// `context` and whether more keys follow. A numbered family (entries
    /// with a digit argument) is listed once, by its `1`.
    public func nextKeys(after prefix: [Shortcut], in context: KeyContext, isRunnable: (ActionID) -> Bool) -> [NextKey] {
        guard let first = prefix.first, let offsets = byFirstKey[first] else { return [] }
        let exactCount = prefix.count + 1
        struct GroupInfo {
            var firstExact: KeyBinding?
            var hasContinuation = false
            var firstActualOffset: Int = -1
            var extraActualOffsets: [Int] = []
        }
        var grouped: [Shortcut: GroupInfo] = [:]
        grouped.reserveCapacity(min(offsets.count, 48))
        var collapsedDigits: [Shortcut: [Int]] = [:]
        for offset in offsets {
            let entry = entries[offset]
            guard entry.keys.count <= Self.maxSequenceLength,
                  Self.keys(entry.keys, hasPrefix: prefix) else { continue }
            let actualKey = entry.keys[prefix.count]
            var key = actualKey
            var collapsed = false
            if entry.keys.count == exactCount, entry.argument != nil, Self.isInDigitRange(key.key) {
                if key.key != "1" {
                    key = Shortcut("1", modifiers: key.modifiers)
                    collapsed = true
                    collapsedDigits[actualKey, default: []].append(offset)
                }
            }
            if var info = grouped[key] {
                if entry.keys.count == exactCount {
                    if info.firstExact == nil { info.firstExact = entry }
                } else {
                    info.hasContinuation = true
                }
                if !collapsed {
                    if info.firstActualOffset < 0 { info.firstActualOffset = offset } else { info.extraActualOffsets.append(offset) }
                }
                grouped[key] = info
            } else {
                grouped[key] = GroupInfo(
                    firstExact: entry.keys.count == exactCount ? entry : nil,
                    hasContinuation: entry.keys.count > exactCount,
                    firstActualOffset: collapsed ? -1 : offset
                )
            }
        }
        var result: [NextKey] = []
        result.reserveCapacity(grouped.count)
        for (key, info) in grouped {
            var winner: KeyBinding?
            if collapsedDigits[key] != nil {
                winner = resolveWinner(after: prefix, reading: key, in: context, isRunnable: isRunnable)
            } else if info.extraActualOffsets.isEmpty {
                if info.firstActualOffset >= 0 {
                    let e = entries[info.firstActualOffset]
                    if e.keys.count == exactCount && e.applies(in: context) && isRunnable(e.command) { winner = e }
                }
            } else {
                var blocked = false
                for offset in info.extraActualOffsets.reversed() {
                    let e = entries[offset]
                    guard e.keys.count == exactCount, e.applies(in: context) else { continue }
                    if !isRunnable(e.command) { if e.when != nil { blocked = true; break }; continue }
                    winner = e; break
                }
                if winner == nil && !blocked && info.firstActualOffset >= 0 {
                    let e = entries[info.firstActualOffset]
                    if e.keys.count == exactCount && e.applies(in: context) && isRunnable(e.command) { winner = e }
                }
            }
            let continues = info.hasContinuation
            var runnable = winner != nil
            if !runnable && continues {
                if info.firstActualOffset >= 0 {
                    let e = entries[info.firstActualOffset]
                    if e.keys.count > exactCount && e.applies(in: context) && isRunnable(e.command) { runnable = true }
                }
                if !runnable {
                    for offset in info.extraActualOffsets {
                        let e = entries[offset]
                        if e.keys.count > exactCount && e.applies(in: context) && isRunnable(e.command) { runnable = true; break }
                    }
                }
            }
            result.append(NextKey(key: key, binding: winner ?? info.firstExact, continues: continues, isRunnable: runnable))
        }
        result.sort { ($0.key.key, $0.key.modifiers.rawValue) < ($1.key.key, $1.key.modifiers.rawValue) }
        return result
    }

    /// Every entry under `prefix`, whatever its `when` clause (the which-key
    /// overlay lists what a prefix offers).
    public func entries(after prefix: [Shortcut]) -> [KeyBinding] {
        guard let first = prefix.first, let offsets = byFirstKey[first] else { return [] }
        var result: [KeyBinding] = []
        for offset in offsets {
            let entry = entries[offset]
            if Self.keys(entry.keys, hasPrefix: prefix) { result.append(entry) }
        }
        return result
    }

    private static func isInDigitRange(_ key: String) -> Bool {
        let utf8 = key.utf8
        if utf8.count == 1, let byte = utf8.first { return byte >= 0x31 && byte <= 0x39 }
        return key >= "1" && key <= "9"
    }

    private static func keys(_ entryKeys: [Shortcut], hasPrefix prefix: [Shortcut]) -> Bool {
        guard entryKeys.count > prefix.count else { return false }
        for index in prefix.indices {
            if entryKeys[index] != prefix[index] { return false }
        }
        return true
    }

    private static func keys(_ entryKeys: [Shortcut], matchesPrefix prefix: [Shortcut], then next: Shortcut) -> Bool {
        guard entryKeys.count == prefix.count + 1, entryKeys[prefix.count] == next else { return false }
        for index in prefix.indices {
            if entryKeys[index] != prefix[index] { return false }
        }
        return true
    }

    private static func keys(_ entryKeys: [Shortcut], strictlyStartsWith prefix: [Shortcut], then next: Shortcut) -> Bool {
        guard entryKeys.count > prefix.count + 1, entryKeys[prefix.count] == next else { return false }
        for index in prefix.indices {
            if entryKeys[index] != prefix[index] { return false }
        }
        return true
    }
}

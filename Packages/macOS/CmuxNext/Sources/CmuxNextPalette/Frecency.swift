public import Foundation

/// Usage history with exponential decay: each use adds 1, and the total
/// halves every `halfLife`. Frequent and recent items score high; an item
/// used 20 times last month and never since fades behind today's picks.
nonisolated public struct FrecencyStore: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        /// Decayed use count as of `lastUsed`.
        public var score: Double
        public var lastUsed: Date

        public init(score: Double, lastUsed: Date) {
            self.score = score
            self.lastUsed = lastUsed
        }
    }

    /// A learned pick: the row the user ran for a typed query start
    /// (palette-ranking.md 5.2). The daemon's history learns them; a local
    /// history (an older daemon, tests) learns them the same way with
    /// ``recordPick(_:query:at:)`` and saves them.
    public struct Pick: Codable, Sendable, Equatable {
        /// The normalized query start (lowercased, white space collapsed).
        public var prefix: String
        public var key: String
        /// Decayed pick count as of `lastUsed` (halves every `pickHalfLife`).
        public var score: Double
        public var lastUsed: Date
        /// The latest row picked for `prefix`.
        public var isLast: Bool

        public init(prefix: String, key: String, score: Double, lastUsed: Date, isLast: Bool) {
            self.prefix = prefix
            self.key = key
            self.score = score
            self.lastUsed = lastUsed
            self.isLast = isLast
        }
    }

    public private(set) var entries: [String: Entry] { didSet { revise() } }
    public var halfLife: TimeInterval { didSet { revise() } }
    /// Oldest entries are dropped beyond this many keys.
    public var capacity: Int { didSet { revise() } }
    /// Learned picks, mirrored from the daemon's history (empty for a local history).
    public private(set) var picks: [Pick] = [] { didSet { revise() } }
    public var pickHalfLife: TimeInterval = 7 * 24 * 60 * 60 { didSet { revise() } }
    /// Usage keys of rows the user hid (mirrored from the daemon's history).
    public private(set) var hidden: Set<String> = [] { didSet { revise() } }
    /// Names this content: it changes with every change, so two stores with the same revision hold
    /// the same history. The palette ranker holds the history of one revision
    /// (`cmux_palette_ranker_install_history`) and a keystroke names it instead of resending it.
    /// Not saved, and not part of `==`; 0 is the empty default history.
    public private(set) var revision: Int64 = 0

    private mutating func revise() { revision = Int64.random(in: 1...Int64.max) }

    public static func == (lhs: FrecencyStore, rhs: FrecencyStore) -> Bool {
        lhs.entries == rhs.entries && lhs.halfLife == rhs.halfLife && lhs.capacity == rhs.capacity
            && lhs.picks == rhs.picks && lhs.pickHalfLife == rhs.pickHalfLife && lhs.hidden == rhs.hidden
    }

    private enum CodingKeys: String, CodingKey {
        case entries, halfLife, capacity, picks
    }

    /// Learned picks are kept for query starts of at most this many characters (the daemon's bound).
    public static let pickPrefixCharacters = 8
    /// At most this many query starts keep picks, and this many rows each (the daemon's bounds).
    public static let pickPrefixCapacity = 512
    public static let picksPerPrefix = 8

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = try container.decode([String: Entry].self, forKey: .entries)
        halfLife = try container.decode(TimeInterval.self, forKey: .halfLife)
        capacity = try container.decode(Int.self, forKey: .capacity)
        // A history saved before local picks has none.
        picks = try container.decodeIfPresent([Pick].self, forKey: .picks) ?? []
        revise()
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
        try container.encode(halfLife, forKey: .halfLife)
        try container.encode(capacity, forKey: .capacity)
        try container.encode(picks, forKey: .picks)
    }

    public init(entries: [String: Entry] = [:], halfLife: TimeInterval = 3 * 24 * 60 * 60, capacity: Int = 500) {
        self.entries = entries
        self.halfLife = halfLife
        self.capacity = capacity
        if self != FrecencyStore.empty { revise() }
    }

    /// The default empty history, revision 0.
    private static let empty = FrecencyStore(emptyDefault: ())

    private init(emptyDefault: Void) {
        entries = [:]
        halfLife = 3 * 24 * 60 * 60
        capacity = 500
    }

    /// The daemon's whole history replaces this mirror (`palette_usage.get`).
    public mutating func replace(entries: [String: Entry], picks: [Pick], halfLife: TimeInterval, pickHalfLife: TimeInterval,
                                 hidden: Set<String> = []) {
        self.entries = entries
        self.picks = picks
        self.hidden = hidden
        self.halfLife = halfLife
        self.pickHalfLife = pickHalfLife
    }

    /// Reset Ranking for a local history: forgets the row's uses and learned picks.
    public mutating func forget(_ key: String) {
        entries.removeValue(forKey: key)
        var droppedLastPrefixes: Set<String> = []
        var kept: [Pick] = []
        kept.reserveCapacity(picks.count)
        for pick in picks {
            if pick.key == key {
                if pick.isLast { droppedLastPrefixes.insert(pick.prefix) }
            } else {
                kept.append(pick)
            }
        }
        // The latest pick of a start whose last row was forgotten is its newest remaining row.
        if !droppedLastPrefixes.isEmpty {
            var newestByPrefix: [String: (index: Int, lastUsed: Date)] = [:]
            newestByPrefix.reserveCapacity(droppedLastPrefixes.count)
            for (index, pick) in kept.enumerated() where droppedLastPrefixes.contains(pick.prefix) {
                if let current = newestByPrefix[pick.prefix] {
                    if pick.lastUsed > current.lastUsed {
                        newestByPrefix[pick.prefix] = (index, pick.lastUsed)
                    }
                } else {
                    newestByPrefix[pick.prefix] = (index, pick.lastUsed)
                }
            }
            for best in newestByPrefix.values {
                kept[best.index].isLast = true
            }
        }
        picks = kept
    }

    /// Clear Search History: forgets every use and learned pick. Hidden rows stay hidden (a
    /// person's choice, not history).
    public mutating func clear() {
        entries.removeAll()
        picks.removeAll()
    }

    /// Every row with uses or learned picks.
    public var rowKeys: Set<String> {
        var keys = Set(entries.keys)
        for pick in picks { keys.insert(pick.key) }
        return keys
    }

    /// The `limit` rows with the strongest uses as of `now` (decayed score, at least 0.05), strongest first, and any
    /// row tied with the last of them: what the empty query's Recent section ranks from (the ranker's
    /// `top_frecency_keys`, cmux-palette-ranker rank.rs). Learned picks rank typed queries only.
    public func strongestKeys(_ limit: Int, now: Date) -> [String] {
        guard limit > 0, !entries.isEmpty else { return [] }
        let invHalfLife = 1.0 / halfLife
        let nowRef = now.timeIntervalSinceReferenceDate
        var scored: [(key: String, score: Double)] = []
        scored.reserveCapacity(entries.count)
        for (key, entry) in entries {
            let elapsed = max(0, nowRef - entry.lastUsed.timeIntervalSinceReferenceDate)
            let score = entry.score * exp2(-elapsed * invHalfLife)
            if score >= 0.05 { scored.append((key, score)) }
        }
        scored.sort { $0.score > $1.score }
        guard scored.count > limit else { return scored.map(\.key) }
        // Rows tied with the cutoff are kept: the ranker orders them by key, in JavaScript's string order.
        let cutoff = scored[limit - 1].score
        var keep = limit
        while keep < scored.count, scored[keep].score >= cutoff { keep += 1 }
        return scored[..<keep].map(\.key)
    }

    /// This history with only its hidden rows: what ranks while `palette.searchHistory` is off.
    public func keepingOnlyHidden() -> FrecencyStore {
        var store = self
        store.clear()
        return store
    }

    /// The query as learned picks key it: trimmed, lowercased, inner runs of white space as one
    /// space (the daemon's `normalized_query`).
    public static func normalizedQuery(_ query: String) -> String {
        var copy = query
        let fast: String? = copy.withUTF8 { buf in
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if !(b == 0x20 || (b >= 0x09 && b <= 0x0D)) { break }
                i += 1
            }
            if i == count { return "" }
            var needsRewrite = (i > 0)
            var outLen = 0
            var inSpace = false
            var lastNonSpaceEnd = i
            var j = i
            while j < count {
                let b = buf[j]
                if b >= 0x80 { return nil }
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    if b != 0x20 || inSpace { needsRewrite = true }
                    inSpace = true
                } else {
                    if b >= 0x41 && b <= 0x5A { needsRewrite = true }
                    if inSpace { outLen += 1; inSpace = false }
                    outLen += 1
                    lastNonSpaceEnd = j + 1
                }
                j += 1
            }
            if lastNonSpaceEnd < count { needsRewrite = true }
            if !needsRewrite { return query }
            return String(unsafeUninitializedCapacity: outLen) { dst in
                var w = 0
                var pendingSpace = false
                var k = i
                while k < lastNonSpaceEnd {
                    let b = buf[k]
                    if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                        pendingSpace = true
                    } else {
                        if pendingSpace { dst[w] = 0x20; w += 1; pendingSpace = false }
                        dst[w] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                        w += 1
                    }
                    k += 1
                }
                return w
            }
        }
        return fast ?? query.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    /// The query starts a pick is recorded under: 1 to ``pickPrefixCharacters`` characters of the
    /// normalized query, trailing white space trimmed, each once (the daemon's `pick_prefixes`).
    public static func pickPrefixes(_ query: String) -> [String] {
        var norm = normalizedQuery(query)
        guard !norm.isEmpty else { return [] }
        let fast: [String]? = norm.withUTF8 { buf in
            for b in buf where b >= 0x80 { return nil }
            let limit = min(buf.count, pickPrefixCharacters)
            var out: [String] = []
            out.reserveCapacity(limit)
            // `norm` has no leading space and no consecutive spaces, so skipping a trailing space
            // at `len - 1` naturally deduplicates without allocating a `Set<String>`.
            for len in 1...limit where buf[len - 1] != 0x20 {
                out.append(String(decoding: UnsafeBufferPointer(rebasing: buf[0..<len]), as: UTF8.self))
            }
            return out
        }
        if let fast { return fast }
        var out: [String] = []
        out.reserveCapacity(pickPrefixCharacters)
        var idx = norm.startIndex
        var count = 0
        while idx < norm.endIndex && count < pickPrefixCharacters {
            let next = norm.index(after: idx)
            if norm[idx] != " " {
                out.append(String(norm[..<next]))
            }
            idx = next
            count += 1
        }
        return out
    }

    /// One learned pick of row `key` for `query`, as the daemon records it: each query start's
    /// decayed count of `key` gains 1 (half-life ``pickHalfLife``) and `key` becomes its latest
    /// pick; the least recent rows and starts beyond the bounds are dropped. An empty query
    /// learns nothing.
    public mutating func recordPick(_ key: String, query: String, at now: Date) {
        let prefixes = Self.pickPrefixes(query)
        guard !prefixes.isEmpty else { return }
        let prefixSet = Set(prefixes)
        var matched: Set<String> = []
        var counts: [String: Int] = [:]
        var oldestNonLast: [String: (index: Int, lastUsed: Date)] = [:]
        for index in picks.indices {
            let prefix = picks[index].prefix
            guard prefixSet.contains(prefix) else { continue }
            counts[prefix, default: 0] += 1
            if picks[index].key == key {
                picks[index].score = pickScore(picks[index], at: now) + 1
                picks[index].lastUsed = now
                picks[index].isLast = true
                matched.insert(prefix)
            } else {
                picks[index].isLast = false
                let used = picks[index].lastUsed
                if let current = oldestNonLast[prefix] {
                    if used < current.lastUsed { oldestNonLast[prefix] = (index, used) }
                } else {
                    oldestNonLast[prefix] = (index, used)
                }
            }
        }
        for prefix in prefixes where !matched.contains(prefix) {
            picks.append(Pick(prefix: prefix, key: key, score: 1, lastUsed: now, isLast: true))
            counts[prefix, default: 0] += 1
        }
        var removedIndices: Set<Int> = []
        for prefix in prefixes where (counts[prefix] ?? 0) > Self.picksPerPrefix {
            if let oldest = oldestNonLast[prefix] { removedIndices.insert(oldest.index) }
        }
        var starts: [String: Date] = [:]
        starts.reserveCapacity(min(picks.count, Self.pickPrefixCapacity + prefixes.count))
        for (index, pick) in picks.enumerated() where !removedIndices.contains(index) {
            if let existing = starts[pick.prefix] {
                if pick.lastUsed > existing { starts[pick.prefix] = pick.lastUsed }
            } else {
                starts[pick.prefix] = pick.lastUsed
            }
        }
        var droppedPrefixes: Set<String> = []
        if starts.count > Self.pickPrefixCapacity {
            droppedPrefixes = Set(starts.sorted { $0.value < $1.value }.prefix(starts.count - Self.pickPrefixCapacity).map(\.key))
        }
        if !removedIndices.isEmpty || !droppedPrefixes.isEmpty {
            var kept: [Pick] = []
            kept.reserveCapacity(picks.count - removedIndices.count)
            for (index, pick) in picks.enumerated() where !removedIndices.contains(index) && !droppedPrefixes.contains(pick.prefix) {
                kept.append(pick)
            }
            picks = kept
        }
    }

    private func pickScore(_ pick: Pick, at now: Date) -> Double {
        pick.score * exp2(-max(0, now.timeIntervalSince(pick.lastUsed)) / pickHalfLife)
    }

    public mutating func record(_ key: String, at now: Date) {
        let current = score(for: key, at: now)
        entries[key] = Entry(score: current + 1, lastUsed: now)
        if entries.count > capacity {
            let oldest = entries.min { $0.value.lastUsed < $1.value.lastUsed }?.key
            if let oldest { entries.removeValue(forKey: oldest) }
        }
    }

    /// Decayed score at `now`. Zero for unknown keys.
    public func score(for key: String, at now: Date) -> Double {
        guard let entry = entries[key] else { return 0 }
        let elapsed: Double = max(0, now.timeIntervalSince(entry.lastUsed))
        let decay: Double = exp2(-elapsed / halfLife)
        return entry.score * decay
    }

    /// Ranking bonus added to a match score. Logarithmic and capped so usage
    /// breaks ties and lifts near matches without beating a clearly better
    /// match.
    public func boost(for key: String, at now: Date) -> Int {
        let s = score(for: key, at: now)
        guard s > 0.01 else { return 0 }
        let scaled: Double = 18 * log2(1 + s)
        return min(Self.maximumBoost, Int(scaled.rounded()))
    }

    public static let maximumBoost = 60
}

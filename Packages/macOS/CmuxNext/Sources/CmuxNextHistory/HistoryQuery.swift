public import Foundation

/// Filter over merged history entries: free text, kinds, time range, and limit.
public nonisolated struct HistoryQuery: Hashable, Sendable {
    public var text: String
    /// Empty matches every kind.
    public var kinds: Set<HistoryEntry.Kind>
    public var range: HistoryRange
    public var limit: Int?
    /// Whose page visits the query returns (RFD 0125 D5). The daemon filters visits
    /// by this on `history.entries.list`; client-side entries (commands, local fallback)
    /// are always the person's.
    public var actor: HistoryActorFilter

    public init(text: String = "", kinds: Set<HistoryEntry.Kind> = [], range: HistoryRange = .all, limit: Int? = nil,
                actor: HistoryActorFilter = .mine) {
        self.text = text
        self.kinds = kinds
        self.range = range
        self.limit = limit
        self.actor = actor
    }

    /// Entries that match, newest first. Every whitespace-separated token
    /// must appear in the entry's search text (case and diacritic
    /// insensitive), in any order.
    public func apply(to entries: [HistoryEntry], now: Date = Date(), calendar: Calendar = .current) -> [HistoryEntry] {
        guard !entries.isEmpty else { return [] }
        if let limit, limit <= 0 { return [] }

        let kindMask = Self.bitmask(for: kinds)
        let interval = range.interval(now: now, calendar: calendar)
        let startRef = interval?.start.timeIntervalSinceReferenceDate
        let endRef = interval?.end.timeIntervalSinceReferenceDate
        let needle = HistoryQueryText.Needle(text)
        var dirCache: [String: Bool] = [:]

        // Bounded top-K min-heap when `limit` is smaller than the corpus: rejects older entries
        // before running `isDisplayable` or text matching, preserving stable `(time, id)` tie order.
        if let limit, limit < entries.count {
            return applyBounded(
                entries: entries,
                limit: limit,
                kindMask: kindMask,
                startRef: startRef,
                endRef: endRef,
                needle: needle,
                dirCache: &dirCache
            )
        }

        var matchedIndices: [Int] = []
        matchedIndices.reserveCapacity(min(entries.count, 128))
        for idx in entries.indices {
            let entry = entries[idx]
            if kindMask != 0 && (kindMask & Self.kindBit(entry.kind)) == 0 { continue }
            if let startRef, let endRef {
                let t = entry.time.timeIntervalSinceReferenceDate
                if t < startRef || t > endRef { continue }
            }
            guard HistoryQueryText.isDisplayable(entry, dirCache: &dirCache),
                  needle.matches(entry) else { continue }
            matchedIndices.append(idx)
        }
        matchedIndices.sort { a, b in
            let ea = entries[a], eb = entries[b]
            if ea.time != eb.time { return ea.time > eb.time }
            if ea.id != eb.id { return ea.id > eb.id }
            return a < b
        }
        if let limit, matchedIndices.count > limit {
            matchedIndices.removeLast(matchedIndices.count - limit)
        }
        return matchedIndices.map { entries[$0] }
    }

    private func applyBounded(
        entries: [HistoryEntry],
        limit: Int,
        kindMask: UInt8,
        startRef: TimeInterval?,
        endRef: TimeInterval?,
        needle: HistoryQueryText.Needle,
        dirCache: inout [String: Bool]
    ) -> [HistoryEntry] {
        // Min-heap of the K best (newest) matching entries; root (index 0) is the oldest/worst in top-K.
        struct Candidate {
            var time: Double
            var index: Int
        }

        @inline(__always)
        func isWorse(_ a: Candidate, than b: Candidate) -> Bool {
            if a.time != b.time { return a.time < b.time }
            let idA = entries[a.index].id
            let idB = entries[b.index].id
            if idA != idB { return idA < idB }
            return a.index > b.index
        }

        var heap: [Candidate] = []
        heap.reserveCapacity(limit)

        for idx in entries.indices {
            let entry = entries[idx]
            if kindMask != 0 && (kindMask & Self.kindBit(entry.kind)) == 0 { continue }
            let t = entry.time.timeIntervalSinceReferenceDate
            if let startRef, let endRef, (t < startRef || t > endRef) { continue }

            let candidate = Candidate(time: t, index: idx)
            if heap.count == limit {
                // Reject entries older than (or sorting after) the K-th newest before URL/text work.
                let worst = heap[0]
                if t < worst.time { continue }
                if t == worst.time && !isWorse(worst, than: candidate) { continue }
            }

            guard HistoryQueryText.isDisplayable(entry, dirCache: &dirCache),
                  needle.matches(entry) else { continue }

            if heap.count < limit {
                heap.append(candidate)
                var child = heap.count &- 1
                while child > 0 {
                    let parent = (child &- 1) >> 1
                    if isWorse(heap[child], than: heap[parent]) {
                        heap.swapAt(child, parent)
                        child = parent
                    } else {
                        break
                    }
                }
            } else {
                heap[0] = candidate
                var parent = 0
                let count = heap.count
                while (parent << 1) &+ 1 < count {
                    let left = (parent << 1) &+ 1
                    let right = left &+ 1
                    var smallest = left
                    if right < count && isWorse(heap[right], than: heap[left]) {
                        smallest = right
                    }
                    if isWorse(heap[smallest], than: heap[parent]) {
                        heap.swapAt(parent, smallest)
                        parent = smallest
                    } else {
                        break
                    }
                }
            }
        }

        heap.sort { a, b in
            if a.time != b.time { return a.time > b.time }
            let idA = entries[a.index].id
            let idB = entries[b.index].id
            if idA != idB { return idA > idB }
            return a.index < b.index
        }
        return heap.map { entries[$0.index] }
    }

    @inline(__always)
    private static func kindBit(_ kind: HistoryEntry.Kind) -> UInt8 {
        switch kind {
        case .page: 1 << 0
        case .location: 1 << 1
        case .closed: 1 << 2
        case .command: 1 << 3
        case .agent: 1 << 4
        }
    }

    private static func bitmask(for kinds: Set<HistoryEntry.Kind>) -> UInt8 {
        var mask: UInt8 = 0
        for kind in kinds { mask |= kindBit(kind) }
        return mask
    }

    static func tokens(_ text: String) -> [String] {
        HistoryQueryText.tokens(text)
    }

    static func matches(_ haystack: String, _ tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return true }
        let folded = fold(haystack)
        return tokens.allSatisfy { folded.contains($0) }
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func isDirectoryPath(_ path: String, cache: inout [String: Bool]) -> Bool {
        if let cached = cache[path] { return cached }
        var isDirectory: ObjCBool = false
        let result = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        cache[path] = result
        return result
    }
}

/// Whose page visits a history read shows (RFD 0125 D5): the person's (the default), agents', or both.
public nonisolated enum HistoryActorFilter: String, CaseIterable, Hashable, Sendable, Codable {
    case mine, agents, all
}

/// A time range for filtering and clearing history.
public nonisolated enum HistoryRange: String, CaseIterable, Hashable, Sendable, Codable {
    case hour, today, week, month, all

    /// The interval ending `now`, or nil for all time.
    public func interval(now: Date, calendar: Calendar = .current) -> DateInterval? {
        switch self {
        case .hour: DateInterval(start: now.addingTimeInterval(-3600), end: now.addingTimeInterval(1))
        case .today: DateInterval(start: calendar.startOfDay(for: now), end: now.addingTimeInterval(1))
        case .week: DateInterval(start: now.addingTimeInterval(-7 * 86_400), end: now.addingTimeInterval(1))
        case .month: DateInterval(start: now.addingTimeInterval(-28 * 86_400), end: now.addingTimeInterval(1))
        case .all: nil
        }
    }

    /// The earliest time the range covers (nil: all time).
    public func start(now: Date, calendar: Calendar = .current) -> Date? {
        interval(now: now, calendar: calendar)?.start
    }
}

nonisolated extension HistoryEntry {
    /// The workspace an entry belongs to, when it has one.
    public var workspaceName: String? {
        switch payload {
        case .location(let location, _): location.workspaceTitle ?? location.workspace
        case .closed(let item): item.workspace
        case .agent(let session): session.workspace
        case .page, .command: nil
        }
    }
}

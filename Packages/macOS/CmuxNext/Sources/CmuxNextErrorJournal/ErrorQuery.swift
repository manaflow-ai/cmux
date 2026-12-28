import CmuxNextErrorCapture
public import Foundation

/// Which entries ``ErrorJournal/entries(_:)`` returns and in what order.
public struct ErrorQuery: Sendable, Equatable {
    /// The order of the answer.
    public enum Order: String, Sendable {
        /// Newest occurrence first.
        case recent
        /// Most occurrences first.
        case count
    }

    /// Only entries seen at or after this date.
    public var since: Date?
    /// Only entries whose source equals one of these or starts with `<one>:`; empty means all.
    public var sources: [String]
    /// Only entries at least this bad.
    public var minimumLevel: ErrorLevel
    /// Only entries whose template or sample contains this text, ignoring case.
    public var text: String?
    /// The order.
    public var order: Order
    /// Most entries returned.
    public var limit: Int

    /// Makes a query; the defaults return the 50 newest entries of every source and level.
    public init(since: Date? = nil, sources: [String] = [], minimumLevel: ErrorLevel = .warning,
                text: String? = nil, order: Order = .recent, limit: Int = 50) {
        self.since = since
        self.sources = sources
        self.minimumLevel = minimumLevel
        self.text = text
        self.order = order
        self.limit = limit
    }

    func matches(_ entry: ErrorEntry) -> Bool {
        Prepared(self).matches(entry)
    }

    /// Precomputed matcher + bounded top-K selector so per-entry evaluation avoids repeated Date
    /// conversion, `source + ":"` allocations, `NSString` bridging, and full-table sorting.
    struct Prepared: Sendable {
        let sinceMs: Int64?
        let sources: [String]
        let minimumLevel: ErrorLevel
        let text: String?
        let asciiNeedleLower: [UInt8]?
        let order: Order
        let limit: Int

        init(_ query: ErrorQuery) {
            sinceMs = query.since.map { Int64($0.timeIntervalSince1970 * 1000) }
            sources = query.sources
            minimumLevel = query.minimumLevel
            order = query.order
            limit = max(0, query.limit)
            if let raw = query.text, !raw.isEmpty {
                text = raw
                var copy = raw
                asciiNeedleLower = copy.withUTF8 { bytes -> [UInt8]? in
                    guard ErrorRedactorFastPath.isASCII(bytes) else { return nil }
                    return bytes.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 | 0x20) : $0 }
                }
            } else {
                text = nil
                asciiNeedleLower = nil
            }
        }

        func matches(_ entry: ErrorEntry) -> Bool {
            if let sinceMs, entry.lastMs < sinceMs { return false }
            if entry.level < minimumLevel { return false }
            if !sources.isEmpty, !matchesAnySource(entry.source) { return false }
            if let text {
                if let needle = asciiNeedleLower {
                    if !containsCaseInsensitiveASCII(entry.template, needle: needle, fallback: text),
                       !containsCaseInsensitiveASCII(entry.sample, needle: needle, fallback: text) {
                        return false
                    }
                } else if entry.template.range(of: text, options: .caseInsensitive) == nil,
                          entry.sample.range(of: text, options: .caseInsensitive) == nil {
                    return false
                }
            }
            return true
        }

        func select<S: Collection>(from entries: S) -> [ErrorEntry] where S.Element == ErrorEntry {
            guard limit > 0 else { return [] }
            let isHigher: (ErrorEntry, ErrorEntry) -> Bool = switch order {
            case .recent: { ($0.lastMs, $0.count) > ($1.lastMs, $1.count) }
            case .count: { ($0.count, $0.lastMs) > ($1.count, $1.lastMs) }
            }
            if limit < entries.count / 2 {
                var heap: [ErrorEntry] = []
                heap.reserveCapacity(limit)
                for entry in entries {
                    // Reject entries below the current K-th best before running text/source matching.
                    if heap.count == limit, !isHigher(entry, heap[0]) { continue }
                    guard matches(entry) else { continue }
                    if heap.count < limit {
                        heap.append(entry)
                        Self.siftUpMin(&heap, from: heap.count - 1, isHigher: isHigher)
                    } else {
                        heap[0] = entry
                        Self.siftDownMin(&heap, from: 0, isHigher: isHigher)
                    }
                }
                heap.sort(by: isHigher)
                return heap
            }
            var matching: [ErrorEntry] = []
            for entry in entries where matches(entry) { matching.append(entry) }
            matching.sort(by: isHigher)
            if matching.count > limit { matching.removeSubrange(limit...) }
            return matching
        }

        private static func siftUpMin(_ heap: inout [ErrorEntry], from index: Int, isHigher: (ErrorEntry, ErrorEntry) -> Bool) {
            var child = index
            while child > 0 {
                let parent = (child - 1) >> 1
                if isHigher(heap[parent], heap[child]) {
                    heap.swapAt(parent, child)
                    child = parent
                } else { break }
            }
        }

        private static func siftDownMin(_ heap: inout [ErrorEntry], from index: Int, isHigher: (ErrorEntry, ErrorEntry) -> Bool) {
            let count = heap.count
            var parent = index
            while (parent << 1) + 1 < count {
                let left = (parent << 1) + 1
                let right = left + 1
                var worst = left
                if right < count, isHigher(heap[left], heap[right]) { worst = right }
                if isHigher(heap[parent], heap[worst]) {
                    heap.swapAt(parent, worst)
                    parent = worst
                } else { break }
            }
        }

        private func matchesAnySource(_ entrySource: String) -> Bool {
            let entryUTF8 = entrySource.utf8
            let entryCount = entryUTF8.count
            for prefix in sources {
                let pCount = prefix.utf8.count
                if entryCount == pCount {
                    if entrySource == prefix { return true }
                } else if entryCount > pCount, entrySource.hasPrefix(prefix),
                          entryUTF8[entryUTF8.index(entryUTF8.startIndex, offsetBy: pCount)] == 0x3A {
                    return true
                }
            }
            return false
        }

        private func containsCaseInsensitiveASCII(_ haystack: String, needle: [UInt8], fallback: String) -> Bool {
            var copy = haystack
            let result: Bool? = copy.withUTF8 { bytes in
                guard ErrorRedactorFastPath.isASCII(bytes) else { return nil }
                let hayCount = bytes.count
                let nCount = needle.count
                guard hayCount >= nCount, let hay = bytes.baseAddress else { return false }
                let firstLower = needle[0]
                let firstUpper = (firstLower >= 0x61 && firstLower <= 0x7A) ? (firstLower & ~0x20) : firstLower
                let lastLower = needle[nCount - 1]
                let lastUpper = (lastLower >= 0x61 && lastLower <= 0x7A) ? (lastLower & ~0x20) : lastLower
                let limit = hayCount - nCount
                var i = 0
                while i <= limit {
                    let b = hay[i]
                    if b == firstLower || b == firstUpper {
                        let tail = hay[i + nCount - 1]
                        if tail == lastLower || tail == lastUpper {
                            var j = 1
                            while j < nCount - 1 {
                                let c = hay[i + j]
                                if ((c >= 0x41 && c <= 0x5A) ? (c | 0x20) : c) != needle[j] { break }
                                j += 1
                            }
                            if j >= nCount - 1 { return true }
                        }
                    }
                    i += 1
                }
                return false
            }
            return result ?? (haystack.range(of: fallback, options: .caseInsensitive) != nil)
        }
    }
}

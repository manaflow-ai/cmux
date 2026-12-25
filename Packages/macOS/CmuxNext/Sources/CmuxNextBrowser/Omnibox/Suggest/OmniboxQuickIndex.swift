public import Foundation

/// One row the quick index found for an input.
public nonisolated struct OmniboxQuickMatch: Hashable, Sendable {
    public var row: OmniboxHistoryRow
    public var score: Double
    /// The input is the start of the row's URL at its host.
    public var hostPrefix: Bool
    /// Inline autocomplete may complete to this row (`OmniboxQuickScore.allowsInlineCompletion`).
    public var allowsInlineCompletion: Bool
    /// `BrowserHistoryRanker.dedupeKey(for: row.url)` and the display URL, computed once at index time.
    public var key: String
    public var display: String

    /// Higher score first, then URL text, so equal input always gives equal output.
    public static func ranks(_ lhs: OmniboxQuickMatch, before rhs: OmniboxQuickMatch) -> Bool {
        lhs.score != rhs.score ? lhs.score > rhs.score : lhs.row.url.absoluteString < rhs.row.url.absoluteString
    }
}

/// The omnibar's in-memory history index (plans/cmux-next/omnibar-suggestions.md,
/// "Quick history index"): one entry per URL, and one sorted array of
/// (word, entry) pairs over the URL's and the title's words, so a word-prefix
/// lookup is a binary search. Multi-word input starts from the rarest word's
/// entries and keeps those whose words cover every other word. Words match at
/// their start; a match inside a word is left to the deep history pass.
/// A value type: the phase A actor owns one per source and nothing shares it.
public nonisolated struct OmniboxQuickIndex: Sendable {
    /// Which rows enter the index.
    public enum Admission: Sendable {
        /// History: typed once, visited twice, or visited in the last 72 hours.
        case significant
        /// Bookmarks and open tabs: every row.
        case all
    }

    public static let defaultCap = 20_000
    static let recentWindow: TimeInterval = 72 * 3_600

    /// One indexed URL with everything a lookup reads, precomputed. A
    /// class, so a lookup touches a reference instead of copying the fields.
    nonisolated final class Entry: Sendable {
        let row: OmniboxHistoryRow
        let key: String
        /// The display URL as shown (`BrowserURLDisplay`).
        let display: String
        /// Lowercased display URL, and the same without `http://`.
        let url: String
        let bare: String
        /// Lowercased host without `www.`.
        let host: String
        /// " " + the lowercased title.
        let titleSpaced: String
        let words: [String]
        /// The host's first word: a host-prefix match always reaches the row
        /// through this word's pair. When it is not one of `words` (or the
        /// host has no word), every pair may carry one (`anyWordLeads`).
        let hostWord: String?
        let anyWordLeads: Bool
        /// The first word of the display URL and the title's words: the only
        /// words a URL-prefix (450) or title-word (300) match can start.
        let urlWord: String?
        let titleWords: [String]
        /// `OmniboxQuickScore.usage` and `.brevity`.
        let usage: Double
        let brevity: Double
        /// `usage + brevity`: the part of the score fixed at index time.
        let fixed: Double
        let hostASCII: Bool
        let urlASCII: Bool
        let titleASCII: Bool

        init(_ row: OmniboxHistoryRow) {
            let display: String
            let host: String
            let fastASCII: Bool
            if let fast = BrowserURLDisplay.fastHTTPDisplayAndHost(row.url) {
                (display, host) = fast
                fastASCII = true
            } else {
                display = BrowserURLDisplay.displayText(for: row.url)
                var h = OmniboxText.fastLowercased(row.url.host(percentEncoded: false) ?? "")
                if h.hasPrefix("www.") { h.removeFirst(4) }
                host = h
                fastASCII = false
            }
            let url = OmniboxText.fastLowercased(display)
            let urlASCII = fastASCII || OmniboxText.isSafeASCII(url)
            let isHTTP = OmniboxText.fastHasPrefix(url, "http://", hayASCII: urlASCII, needleASCII: true)
            let bare = isHTTP ? String(url.dropFirst(7)) : url
            let title = row.title.map(OmniboxText.fastLowercased) ?? ""
            let usage = OmniboxQuickScore.usage(visitCount: row.visitCount, typedCount: row.typedCount)
            let brevity = OmniboxQuickScore.brevity(urlLength: urlASCII ? url.utf8.count : url.count)
            self.row = row
            self.display = display
            self.url = url
            self.bare = bare
            // `BrowserHistoryRanker.dedupeKey`, without a second display pass.
            key = (urlASCII ? bare.utf8.last == 0x2F : bare.hasSuffix("/")) ? String(bare.dropLast()) : bare
            self.host = host
            titleSpaced = " " + title
            let urlWords = OmniboxText.words(bare)
            let titleWords = OmniboxText.words(title)
            var seen = Set<String>(minimumCapacity: urlWords.count + titleWords.count)
            var uniqueWords: [String] = []
            uniqueWords.reserveCapacity(urlWords.count + titleWords.count)
            for w in urlWords where seen.insert(w).inserted { uniqueWords.append(w) }
            for w in titleWords where seen.insert(w).inserted { uniqueWords.append(w) }
            words = uniqueWords
            self.titleWords = titleWords
            urlWord = isHTTP ? OmniboxText.firstWord(url) : urlWords.first
            let lead = OmniboxText.firstWord(host)
            hostWord = lead
            anyWordLeads = !host.isEmpty && !(lead.map { seen.contains($0) } ?? false)
            self.usage = usage
            self.brevity = brevity
            fixed = usage + brevity
            hostASCII = fastASCII || OmniboxText.isSafeASCII(host)
            self.urlASCII = urlASCII
            titleASCII = OmniboxText.isSafeASCII(titleSpaced)
        }

        /// Whether a host-prefix match may reach this row through `word`.
        func leads(_ word: String) -> Bool { anyWordLeads || word == hostWord }

        /// Whether a host-prefix match may reach this row through a word starting with `prefix`.
        func leadsPrefix(_ prefix: String, prefixASCII: Bool = false) -> Bool {
            if anyWordLeads { return true }
            guard let hostWord else { return false }
            return OmniboxText.fastHasPrefixUnknownHay(hostWord, prefix, needleASCII: prefixASCII)
        }
    }

    public let cap: Int
    public let admission: Admission
    var entries: [Entry?] = []
    /// `entries[id]?.fixed`, unboxed, so pruning reads no entry (-inf: free).
    var fixed: [Double] = []
    var ids: [String: Int32] = [:]
    var freeIDs: [Int32] = []
    /// Sorted by word; `wordEntries[i]` is the entry of `words[i]`, and
    /// `wordStartsHost[i]` says whether the word starts that entry's host.
    var words: [String] = []
    var wordEntries: [Int32] = []
    var wordStartsHost: [Bool] = []
    /// Prefixes up to this many characters get a `shortLists` entry.
    static let shortLength = 3
    /// For every prefix of one to `shortLength` characters, the entries with a word that
    /// starts with it, by their best score through that prefix
    /// (`fixed + cap`, highest first; ties: lower id). A short input matches
    /// thousands of rows; walking them best-first stops as soon as no
    /// further row can enter the result.
    var shortLists: [String: [ShortItem]] = [:]

    struct ShortItem: Sendable {
        var id: Int32
        /// `fixed + cap(prefix)`: the score without recency at best.
        var key: Double

        func precedes(_ other: ShortItem) -> Bool { key != other.key ? key > other.key : id < other.id }
    }

    public init(cap: Int = OmniboxQuickIndex.defaultCap, admission: Admission = .significant) {
        self.cap = cap
        self.admission = admission
    }

    /// URLs in the index.
    public var count: Int { ids.count }

    public func contains(_ url: URL) -> Bool { ids[BrowserHistoryRanker.dedupeKey(for: url)] != nil }

    public mutating func apply(_ change: OmniboxHistoryChange, now: Date) {
        switch change {
        case .reset(let rows): reset(rows, now: now)
        case .upsert(let rows): rows.forEach { upsert($0, now: now) }
        case .remove(let urls): urls.forEach { remove($0) }
        }
    }

    // MARK: Building

    /// Replaces every entry. Over `cap`, the rows with the lowest usage and
    /// recency stay out.
    public mutating func reset(_ rows: [OmniboxHistoryRow], now: Date) {
        var unique = Dictionary<String, Entry>(minimumCapacity: min(rows.count, cap))
        for row in rows where admits(row, now: now) {
            let entry = Self.entry(row)
            if let existing = unique[entry.key], existing.row.lastVisit >= row.lastVisit { continue }
            unique[entry.key] = entry
        }
        var kept: [Entry]
        if unique.count > cap {
            var ranked = unique.values.map { ($0, Self.retention($0, now: now)) }
            ranked.sort { $0.1 > $1.1 }
            kept = ranked.prefix(cap).map(\.0)
        } else {
            kept = Array(unique.values)
        }
        entries = kept.map { Optional($0) }
        fixed = kept.map(\.fixed)
        freeIDs = []
        ids = Dictionary(minimumCapacity: kept.count)
        var pairs: [(word: String, id: Int32, startsHost: Bool, rank: Double)] = []
        pairs.reserveCapacity(kept.count * 6)
        for (index, entry) in kept.enumerated() {
            let id = Int32(index)
            ids[entry.key] = id
            for word in entry.words {
                let starts = entry.leads(word)
                pairs.append((word, id, starts, entry.fixed + (starts ? OmniboxQuickScore.hostPrefix : 0)))
            }
        }
        pairs.sort {
            let cmp = OmniboxText.fastCompare($0.word, $1.word)
            if cmp != 0 { return cmp < 0 }
            return $0.rank != $1.rank ? $0.rank > $1.rank : $0.id < $1.id
        }
        words = pairs.map(\.word)
        wordEntries = pairs.map(\.id)
        wordStartsHost = pairs.map(\.startsHost)
        var lists: [String: [ShortItem]] = [:]
        var prefixCaps: [String: Double] = [:]
        prefixCaps.reserveCapacity(32)
        for (index, entry) in kept.enumerated() {
            let id = Int32(index)
            entry.shortPrefixCaps(into: &prefixCaps)
            for (prefix, cap) in prefixCaps {
                lists[prefix, default: []].append(ShortItem(id: id, key: entry.fixed + cap))
            }
        }
        for idx in lists.indices { lists.values[idx].sort { $0.precedes($1) } }
        shortLists = lists
    }

    /// Adds or replaces one URL; a row that is no longer admitted leaves.
    public mutating func upsert(_ row: OmniboxHistoryRow, now: Date) {
        let entry = Self.entry(row)
        if let id = ids[entry.key] {
            guard admits(row, now: now) else { unlinkWords(of: id); return drop(id, key: entry.key) }
            let old = entries[Int(id)]
            entries[Int(id)] = entry
            fixed[Int(id)] = entry.fixed
            guard let old else { return linkWords(of: id) }
            let sameWords = old.words == entry.words && old.hostWord == entry.hostWord && old.anyWordLeads == entry.anyWordLeads
            if sameWords, old.fixed == entry.fixed, old.urlWord == entry.urlWord, old.titleWords == entry.titleWords { return }
            unlink(id: id, entry: old, words: !sameWords)
            link(id: id, entry: entry, words: !sameWords)
            return
        }
        guard admits(row, now: now) else { return }
        if ids.count >= cap {
            guard let weakest = weakestID(now: now),
                  let weakestEntry = entries[Int(weakest)],
                  Self.retention(weakestEntry, now: now) < Self.retention(entry, now: now) else { return }
            unlinkWords(of: weakest)
            drop(weakest, key: weakestEntry.key)
        }
        let id: Int32
        if let reused = freeIDs.popLast() {
            id = reused
            entries[Int(id)] = entry
            fixed[Int(id)] = entry.fixed
        } else {
            id = Int32(entries.count)
            entries.append(entry)
            fixed.append(entry.fixed)
        }
        ids[entry.key] = id
        linkWords(of: id)
    }

    public mutating func remove(_ url: URL) {
        let key = BrowserHistoryRanker.dedupeKey(for: url)
        guard let id = ids[key] else { return }
        unlinkWords(of: id)
        drop(id, key: key)
    }

    func admits(_ row: OmniboxHistoryRow, now: Date) -> Bool {
        switch admission {
        case .all: true
        case .significant: row.typedCount > 0 || row.visitCount >= 2 || now.timeIntervalSince(row.lastVisit) <= Self.recentWindow
        }
    }

    static func entry(_ row: OmniboxHistoryRow) -> Entry { Entry(row) }

    /// What decides which rows leave first over the cap.
    static func retention(_ entry: Entry, now: Date) -> Double {
        entry.usage + OmniboxQuickScore.recency(lastVisit: entry.row.lastVisit, now: now)
    }

    private func weakestID(now: Date) -> Int32? {
        var weakest: (id: Int32, value: Double)?
        for (index, entry) in entries.enumerated() {
            guard let entry else { continue }
            let value = Self.retention(entry, now: now)
            if weakest.map({ value < $0.value }) ?? true { weakest = (Int32(index), value) }
        }
        return weakest?.id
    }

    private mutating func drop(_ id: Int32, key: String) {
        entries[Int(id)] = nil
        fixed[Int(id)] = -.infinity
        ids[key] = nil
        freeIDs.append(id)
    }

    private mutating func linkWords(of id: Int32) {
        guard let entry = entries[Int(id)] else { return }
        link(id: id, entry: entry, words: true)
    }

    private mutating func link(id: Int32, entry: Entry, words includeWords: Bool) {
        if includeWords {
            for word in entry.words {
                let index = lowerBound(word)
                words.insert(word, at: index)
                wordEntries.insert(id, at: index)
                wordStartsHost.insert(entry.leads(word), at: index)
            }
        }
        var prefixCaps: [String: Double] = [:]
        entry.shortPrefixCaps(into: &prefixCaps)
        for (prefix, cap) in prefixCaps {
            Self.insert(ShortItem(id: id, key: entry.fixed + cap), into: &shortLists[prefix, default: []])
        }
    }

    private static func insert(_ item: ShortItem, into list: inout [ShortItem]) {
        list.insert(item, at: slot(of: item, in: list))
    }

    private static func remove(id: Int32, key: Double, from list: inout [ShortItem]) -> Bool {
        let index = slot(of: ShortItem(id: id, key: key), in: list)
        if list.indices.contains(index), list[index].id == id { list.remove(at: index) }
        else if let found = list.firstIndex(where: { $0.id == id }) { list.remove(at: found) }
        return list.isEmpty
    }

    /// Where `item` goes (or is) in a short list.
    static func slot(of item: ShortItem, in list: [ShortItem]) -> Int {
        var low = 0, high = list.count
        while low < high {
            let middle = (low + high) / 2
            if list[middle].precedes(item) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private mutating func unlinkWords(of id: Int32) {
        guard let entry = entries[Int(id)] else { return }
        unlink(id: id, entry: entry, words: true)
    }

    private mutating func unlink(id: Int32, entry: Entry, words includeWords: Bool) {
        if includeWords {
            for word in entry.words {
                var index = lowerBound(word)
                while index < words.count, words[index] == word {
                    if wordEntries[index] == id {
                        words.remove(at: index)
                        wordEntries.remove(at: index)
                        wordStartsHost.remove(at: index)
                        break
                    }
                    index += 1
                }
            }
        }
        var prefixCaps: [String: Double] = [:]
        entry.shortPrefixCaps(into: &prefixCaps)
        for (prefix, cap) in prefixCaps {
            guard let index = shortLists.index(forKey: prefix) else { continue }
            if Self.remove(id: id, key: entry.fixed + cap, from: &shortLists.values[index]) {
                shortLists.remove(at: index)
            }
        }
    }
}

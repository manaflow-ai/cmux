public import Foundation

nonisolated extension OmniboxQuickIndex {
    /// The best `limit` rows for `text`, best first (`OmniboxQuickMatch.ranks`).
    ///
    /// Candidates: every word of every input token must start a word of the
    /// row; the lookup starts from the rarest word's pairs. Each candidate is
    /// then scored with `OmniboxQuickScore`, which also drops rows where a
    /// token matches neither the URL nor the title. A candidate whose best
    /// possible score cannot reach the current last row is skipped without
    /// any string work, which keeps one-letter input cheap.
    public func search(_ text: String, now: Date, limit: Int) -> [OmniboxQuickMatch] {
        guard limit > 0, !entries.isEmpty, text.utf16.count <= OmniboxText.maxInputLength else { return [] }
        let tokens = OmniboxText.queryTokens(text)
        var seen = Set<String>()
        let lookups = tokens.flatMap(OmniboxText.words).filter { seen.insert($0).inserted }
        guard !lookups.isEmpty else { return [] }
        enum CandidateList {
            case short([ShortItem])
            case range(Range<Int>)
            var count: Int {
                switch self {
                case .short(let list): list.count
                case .range(let range): range.count
                }
            }
        }
        var bestSeed: (word: String, list: CandidateList)?
        for word in lookups {
            let list: CandidateList
            if word.count <= Self.shortLength {
                guard let items = shortLists[word], !items.isEmpty else { return [] }
                list = .short(items)
            } else {
                let range = prefixRange(word)
                guard !range.isEmpty else { return [] }
                list = .range(range)
            }
            if bestSeed.map({ list.count < $0.list.count }) ?? true {
                bestSeed = (word, list)
            }
        }
        guard let seed = bestSeed else { return [] }
        let others = lookups.filter { $0 != seed.word }
        let spaced = tokens.map { " " + $0 }
        let prefix = OmniboxText.urlPrefix(text)
        let single = tokens.count == 1 && !prefix.isEmpty

        // The best match term a row can reach: only the first token can score
        // a host prefix (600) or a URL prefix (450), every other token at most
        // a title word (300). When the seed is the first token's first word, a
        // pair whose word does not start the host cannot reach 600 through it
        // (the row's host word, if it has the prefix, is its own pair).
        let rest = OmniboxQuickScore.titleWord * Double(tokens.count - 1)
        let seedLeads = OmniboxText.words(tokens[0]).first == seed.word
        let hostBound = (OmniboxQuickScore.hostPrefix + rest) / Double(tokens.count) + OmniboxQuickScore.maxRecency
        let otherBound = (OmniboxQuickScore.urlPrefix + rest) / Double(tokens.count) + OmniboxQuickScore.maxRecency
        // The last kept score once `best` is full: a row whose best possible
        // score is below it cannot enter.
        var floor = -Double.infinity
        var best: [OmniboxQuickMatch] = []
        var bestIDs: [Int] = []
        best.reserveCapacity(limit + 1)
        func consider(_ id: Int, _ entry: Entry) {
            guard !bestIDs.contains(id), others.allSatisfy({ word in entry.words.contains { $0.hasPrefix(word) } }),
                  let match = OmniboxQuickScore.match(tokens: tokens, spaced: spaced, host: entry.host, url: entry.url,
                                                      titleSpaced: entry.titleSpaced) else { return }
            if best.count == limit, match + entry.fixed + OmniboxQuickScore.maxRecency + 1e-9 < floor { return }
            let row = entry.row
            let score = match + entry.usage + OmniboxQuickScore.recency(lastVisit: row.lastVisit, now: now) + entry.brevity
            if best.count == limit, score < floor { return }
            let hostPrefix = single && entry.bare.hasPrefix(prefix)
            let candidate = OmniboxQuickMatch(
                row: row,
                score: score,
                hostPrefix: hostPrefix,
                allowsInlineCompletion: OmniboxQuickScore.allowsInlineCompletion(
                    hostPrefix: hostPrefix, visitCount: row.visitCount, typedCount: row.typedCount),
                key: entry.key, display: entry.display
            )
            guard best.count < limit || OmniboxQuickMatch.ranks(candidate, before: best[best.count - 1]) else { return }
            let index = best.firstIndex { OmniboxQuickMatch.ranks(candidate, before: $0) } ?? best.count
            best.insert(candidate, at: index)
            bestIDs.insert(id, at: index)
            if best.count > limit {
                best.removeLast()
                bestIDs.removeLast()
            }
            if best.count == limit { floor = best[limit - 1].score }
        }

        switch seed.list {
        case .short(let list):
            // One token whose first word is the seed: an item's key plus the
            // most recency is the row's best score, and keys only fall, so the
            // walk stops at the first item below the floor.
            let exact = tokens.count == 1 && seedLeads
            for item in list {
                let id = Int(item.id)
                if exact {
                    if item.key + OmniboxQuickScore.maxRecency < floor { break }
                } else if fixed[id] + hostBound < floor {
                    continue
                }
                guard let entry = entries[id] else { continue }
                if !exact, seedLeads, !entry.leadsPrefix(seed.word), fixed[id] + otherBound < floor { continue }
                consider(id, entry)
            }
            return best
        case .range(let range):
            for pair in range {
                let id = Int(wordEntries[pair])
                if fixed[id] + (seedLeads && !wordStartsHost[pair] ? otherBound : hostBound) < floor { continue }
                guard let entry = entries[id] else { continue }
                consider(id, entry)
            }
            return best
        }
    }

    /// The `limit` most recently visited rows in the index, newest first (for zero-prefix focus suggestions).
    public func recent(now: Date, limit: Int) -> [OmniboxQuickMatch] {
        guard limit > 0, !entries.isEmpty else { return [] }
        func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
            if lhs.row.lastVisit != rhs.row.lastVisit { return lhs.row.lastVisit > rhs.row.lastVisit }
            if lhs.row.visitCount != rhs.row.visitCount { return lhs.row.visitCount > rhs.row.visitCount }
            return lhs.row.url.absoluteString < rhs.row.url.absoluteString
        }
        var best: [Entry] = []
        best.reserveCapacity(limit + 1)
        var worstVisit = Date.distantPast
        for case let entry? in entries {
            if best.count == limit {
                if entry.row.lastVisit < worstVisit { continue }
                guard precedes(entry, best[limit - 1]) else { continue }
            }
            let index = best.firstIndex { precedes(entry, $0) } ?? best.count
            best.insert(entry, at: index)
            if best.count > limit { best.removeLast() }
            if best.count == limit { worstVisit = best[limit - 1].row.lastVisit }
        }
        return best.map { entry in
            let row = entry.row
            return OmniboxQuickMatch(
                row: row,
                score: OmniboxQuickScore.recency(lastVisit: row.lastVisit, now: now) + entry.usage,
                hostPrefix: false,
                allowsInlineCompletion: false,
                key: entry.key,
                display: entry.display
            )
        }
    }

    /// Every admitted row (tests compare the index with a linear scan).
    public var rows: [OmniboxHistoryRow] { entries.compactMap { $0?.row } }
}

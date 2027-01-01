public import Foundation

nonisolated extension OmniboxQuickIndex {
    /// Pre-parsed query tokens/words shared across history, bookmarks, and open-tab lookups in one Phase A pass.
    struct QueryPlan {
        let tokens: [String]
        let tokensASCII: [Bool]
        let lookups: [String]
        let firstTokenLeadWord: String?
        let spaced: [String]
        let prefix: String
        let prefixASCII: Bool
        let single: Bool

        init?(_ text: String) {
            guard text.utf16.count <= OmniboxText.maxInputLength else { return nil }
            let tokens = OmniboxText.queryTokens(text)
            guard !tokens.isEmpty else { return nil }
            var lookups: [String] = []
            var firstTokenLeadWord: String?
            if tokens.count == 1 {
                let w = OmniboxText.words(tokens[0])
                firstTokenLeadWord = w.first
                if w.count <= 1 {
                    lookups = w
                } else {
                    var seen = Set<String>(minimumCapacity: w.count)
                    lookups = w.filter { seen.insert($0).inserted }
                }
            } else {
                var seen = Set<String>()
                for (idx, token) in tokens.enumerated() {
                    let w = OmniboxText.words(token)
                    if idx == 0 { firstTokenLeadWord = w.first }
                    for word in w where seen.insert(word).inserted { lookups.append(word) }
                }
            }
            guard !lookups.isEmpty else { return nil }
            self.tokens = tokens
            self.tokensASCII = tokens.map(OmniboxText.isSafeASCII)
            self.lookups = lookups
            self.firstTokenLeadWord = firstTokenLeadWord
            self.spaced = tokens.map { " " + $0 }
            let prefix = OmniboxText.urlPrefix(text)
            self.prefix = prefix
            self.prefixASCII = OmniboxText.isSafeASCII(prefix)
            self.single = tokens.count == 1 && !prefix.isEmpty
        }
    }

    /// The best `limit` rows for `text`, best first (`OmniboxQuickMatch.ranks`).
    ///
    /// Candidates: every word of every input token must start a word of the
    /// row; the lookup starts from the rarest word's pairs. Each candidate is
    /// then scored with `OmniboxQuickScore`, which also drops rows where a
    /// token matches neither the URL nor the title. A candidate whose best
    /// possible score cannot reach the current last row is skipped without
    /// any string work, which keeps one-letter input cheap.
    public func search(_ text: String, now: Date, limit: Int) -> [OmniboxQuickMatch] {
        guard limit > 0, !entries.isEmpty, let plan = QueryPlan(text) else { return [] }
        return search(plan, now: now, limit: limit)
    }

    /// `inlineOnly`: only rows the input may complete to inline (`OmniboxQuickMatch.allowsInlineCompletion`).
    func search(_ plan: QueryPlan, now: Date, limit: Int, inlineOnly: Bool = false) -> [OmniboxQuickMatch] {
        guard limit > 0, !entries.isEmpty, plan.single || !inlineOnly else { return [] }
        let tokens = plan.tokens
        let tokensASCII = plan.tokensASCII
        let lookups = plan.lookups
        let spaced = plan.spaced
        let prefix = plan.prefix
        let prefixASCII = plan.prefixASCII
        let single = plan.single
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
        let seedASCII = OmniboxText.isSafeASCII(seed.word)
        let others = lookups.count == 1 ? [] : lookups.filter { $0 != seed.word }
        let othersASCII = others.map(OmniboxText.isSafeASCII)

        // The best match term a row can reach: only the first token can score
        // a host prefix (600) or a URL prefix (450), every other token at most
        // a title word (300). When the seed is the first token's first word, a
        // pair whose word does not start the host cannot reach 600 through it
        // (the row's host word, if it has the prefix, is its own pair).
        let rest = OmniboxQuickScore.titleWord * Double(tokens.count - 1)
        let seedLeads = plan.firstTokenLeadWord == seed.word
        let hostBound = (OmniboxQuickScore.hostPrefix + rest) / Double(tokens.count) + OmniboxQuickScore.maxRecency
        let otherBound = (OmniboxQuickScore.urlPrefix + rest) / Double(tokens.count) + OmniboxQuickScore.maxRecency
        // The last kept score once `best` is full: a row whose best possible
        // score is below it cannot enter.
        var floor = -Double.infinity
        var best: [OmniboxQuickMatch] = []
        var bestIDs: [Int] = []
        best.reserveCapacity(limit + 1)
        bestIDs.reserveCapacity(limit + 1)
        func consider(_ id: Int, _ entry: Entry) {
            guard !bestIDs.contains(id) else { return }
            let row = entry.row
            let hostPrefix = single && OmniboxText.fastHasPrefix(entry.bare, prefix, hayASCII: entry.urlASCII, needleASCII: prefixASCII)
            let allowsInline = OmniboxQuickScore.allowsInlineCompletion(
                hostPrefix: hostPrefix, visitCount: row.visitCount, typedCount: row.typedCount)
            if inlineOnly, !allowsInline { return }
            if !others.isEmpty {
                for oi in others.indices {
                    let word = others[oi], ascii = othersASCII[oi]
                    var matched = false
                    for ew in entry.words where OmniboxText.fastHasPrefixUnknownHay(ew, word, needleASCII: ascii) {
                        matched = true; break
                    }
                    if !matched { return }
                }
            }
            guard let match = OmniboxQuickScore.match(
                tokens: tokens, spaced: spaced, tokensASCII: tokensASCII,
                host: entry.host, url: entry.url, titleSpaced: entry.titleSpaced,
                hostASCII: entry.hostASCII, urlASCII: entry.urlASCII, titleASCII: entry.titleASCII
            ) else { return }
            if best.count == limit, match + entry.fixed + OmniboxQuickScore.maxRecency + 1e-9 < floor { return }
            let score = match + entry.usage + OmniboxQuickScore.recency(lastVisit: row.lastVisit, now: now) + entry.brevity
            if best.count == limit, score < floor { return }
            let candidate = OmniboxQuickMatch(
                row: row,
                score: score,
                hostPrefix: hostPrefix,
                allowsInlineCompletion: allowsInline,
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
            // `list` is sorted descending by `item.key = fixed + cap(seed.word)` (cap >= substring = 150).
            // When `seedLeads`, token 0 scores <= cap and remaining k-1 tokens score <= titleWord (300),
            // so `fixed + match <= item.key + (300 - 150)*(k-1)/k`; otherwise `fixed <= item.key - 150`.
            // Stopping at the first item whose upper bound falls below `floor` prunes both 1- and multi-token walks.
            let exact = tokens.count == 1 && seedLeads
            let breakBias = seedLeads
                ? (OmniboxQuickScore.titleWord - OmniboxQuickScore.substring) * Double(tokens.count - 1) / Double(tokens.count)
                  + OmniboxQuickScore.maxRecency + 1e-9
                : hostBound - OmniboxQuickScore.substring + 1e-9
            for item in list {
                let id = Int(item.id)
                if exact {
                    if item.key + OmniboxQuickScore.maxRecency < floor { break }
                } else {
                    if item.key + breakBias < floor { break }
                    if fixed[id] + hostBound < floor { continue }
                }
                guard let entry = entries[id] else { continue }
                if !exact, seedLeads, !entry.leadsPrefix(seed.word, prefixASCII: seedASCII), fixed[id] + otherBound < floor { continue }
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

    // MARK: Lookup

    /// The first index whose word is not below `word`.
    func lowerBound(_ word: String) -> Int {
        let wordASCII = OmniboxText.isSafeASCII(word)
        var low = 0, high = words.count
        while low < high {
            let middle = (low + high) / 2
            if OmniboxText.fastLess(words[middle], word, rhsASCII: wordASCII) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The pairs whose word starts with `prefix`: words below the prefix come
    /// first, then every word with the prefix, then the rest.
    func prefixRange(_ prefix: String) -> Range<Int> {
        let prefixASCII = OmniboxText.isSafeASCII(prefix)
        let start = lowerBound(prefix)
        var low = start, high = words.count
        while low < high {
            let middle = (low + high) / 2
            if OmniboxText.fastHasPrefixUnknownHay(words[middle], prefix, needleASCII: prefixASCII) {
                low = middle + 1
            } else { high = middle }
        }
        return start..<low
    }

    /// Every admitted row (tests compare the index with a linear scan).
    public var rows: [OmniboxHistoryRow] { entries.compactMap { $0?.row } }
}

nonisolated extension OmniboxQuickIndex.Entry {
    @inline(__always)
    private static func forEachPrefix(of word: String, _ body: (String) -> Void) {
        let maxLen = OmniboxQuickIndex.shortLength
        if OmniboxText.isSafeASCII(word), let ok: Bool = word.utf8.withContiguousStorageIfAvailable({ buf in
            let limit = min(maxLen, buf.count)
            for len in 1...max(1, limit) where len <= limit {
                body(String(decoding: UnsafeBufferPointer(rebasing: buf[0..<len]), as: UTF8.self))
            }
            return true
        }), ok { return }
        var end = word.startIndex
        for _ in 0..<maxLen {
            guard end < word.endIndex else { break }
            end = word.index(after: end)
            body(String(word[..<end]))
        }
    }

    /// Populates `out` with `(prefix -> cap)` for every 1..shortLength prefix of `words`, reusing the buffer.
    func shortPrefixCaps(into out: inout [String: Double]) {
        out.removeAll(keepingCapacity: true)
        for word in words {
            Self.forEachPrefix(of: word) { p in if out[p] == nil { out[p] = OmniboxQuickScore.substring } }
        }
        for word in titleWords {
            Self.forEachPrefix(of: word) { p in
                if let cur = out[p], cur < OmniboxQuickScore.titleWord { out[p] = OmniboxQuickScore.titleWord }
            }
        }
        if let urlWord {
            Self.forEachPrefix(of: urlWord) { p in
                if let cur = out[p], cur < OmniboxQuickScore.urlPrefix { out[p] = OmniboxQuickScore.urlPrefix }
            }
        }
        if anyWordLeads {
            for idx in out.indices { out.values[idx] = OmniboxQuickScore.hostPrefix }
        } else if let hostWord {
            Self.forEachPrefix(of: hostWord) { p in if out[p] != nil { out[p] = OmniboxQuickScore.hostPrefix } }
        }
    }
}

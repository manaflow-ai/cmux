public import Foundation

/// One phase A query: everything the local rows depend on, as a value, so
/// the phase A actor never reads main-actor state.
public nonisolated struct OmniboxLocalQuery: Sendable {
    public var generation: UInt64
    public var gate: OmniboxGenerationGate
    /// The typed text, trimmed.
    public var text: String
    public var resolver: OmniboxResolver
    public var maxRows: Int
    /// Enabled sources, in tie-break order.
    public var sources: [OmniboxSource]
    public var inlineAutocomplete: Bool
    /// The tab that asks: never offered as its own Switch to Tab row. The open tabs themselves are the index's
    /// (`OmniboxLocalIndex.setOpenTab`), kept as tabs open, navigate and close; a query carries none of them.
    public var excludedTab: String?
    public var now: Date

    public init(generation: UInt64, gate: OmniboxGenerationGate, text: String, resolver: OmniboxResolver, maxRows: Int = 8,
                sources: [OmniboxSource] = OmniboxSource.defaultOrder, inlineAutocomplete: Bool = true, excludedTab: String? = nil,
                now: Date = Date()) {
        self.generation = generation
        self.gate = gate
        self.text = text
        self.resolver = resolver
        self.maxRows = maxRows
        self.sources = sources
        self.inlineAutocomplete = inlineAutocomplete
        self.excludedTab = excludedTab
        self.now = now
    }
}

/// Phase A of the suggestion pipeline (plans/cmux-next/omnibar-suggestions.md,
/// "Pipeline"): the what-you-typed row, then the quick history index, open
/// tabs and bookmarks, merged, pure and synchronous. Inline autocomplete
/// comes only from here: the top row after what-you-typed, when its match
/// allows it.
public nonisolated struct OmniboxPhaseA {
    public init() {}

    static let bookmarkLimit = 4
    static let tabLimit = 3

    /// The local rows for `query`. `sites` are front pages (`OmniboxSiteRows`): the best one is a history row when it
    /// may complete inline. `tabKeys` maps a tab row's dedupe key to the open tabs on it, in key order.
    public static func rows(for query: OmniboxLocalQuery, history: OmniboxQuickIndex, sites: OmniboxQuickIndex = OmniboxQuickIndex(),
                            bookmarks: OmniboxQuickIndex, tabs: OmniboxQuickIndex, tabKeys: [String: [String]]) -> [BrowserSuggestion] {
        let text = query.text
        let typed = Self.primary(for: text, resolver: query.resolver)
        var result = typed.map { [$0] } ?? []
        if typed?.kind == .navigate, let alternative = Self.intranetSearch(for: text, resolver: query.resolver) {
            result.append(alternative)
        }
        let leading = result.count
        if text.isEmpty {
            return Self.zeroPrefixRows(for: query, history: history, bookmarks: bookmarks, tabs: tabs, tabKeys: tabKeys)
        }
        guard text.utf16.count <= OmniboxText.maxInputLength else { return result }
        let plan = OmniboxQuickIndex.QueryPlan(text)
        var candidates: [(row: BrowserSuggestion, key: String, order: Int, inline: Bool)] = []
        for (order, source) in query.sources.enumerated() {
            switch source {
            case .history:
                guard let plan else { continue }
                for match in history.search(plan, now: query.now, limit: query.maxRows) {
                    candidates.append((Self.row(match, kind: .history), match.key, order, match.allowsInlineCompletion))
                }
                if let match = sites.search(plan, now: query.now, limit: 1).first, match.allowsInlineCompletion {
                    candidates.append((Self.row(match, kind: .history), match.key, order, true))
                }
            case .bookmarks:
                guard let plan else { continue }
                for match in bookmarks.search(plan, now: query.now, limit: bookmarkLimit) {
                    candidates.append((Self.row(match, kind: .bookmark), match.key, order, match.allowsInlineCompletion))
                }
            case .tabs:
                // One more match than shown when the asking tab may take one: it is never its own row.
                guard let plan else { continue }
                var offered = 0
                for match in tabs.search(plan, now: query.now, limit: tabLimit + (query.excludedTab == nil ? 0 : 1)) where offered < tabLimit {
                    guard let key = tabKeys[match.key]?.first(where: { $0 != query.excludedTab }) else { continue }
                    var tab = Self.row(match, kind: .switchToTab)
                    tab.detail = Strings.switchToTab
                    tab.tabKey = key
                    candidates.append((tab, match.key, order, false))
                    offered += 1
                }
            case .calculator:
                if let answer = OmniboxCalculator.row(for: text) { candidates.append((answer, "answer:" + answer.title, order, false)) }
            case .search:
                break
            }
        }
        // Chromium internal page names, after every source in tie-break order.
        for page in OmniboxInternalPages.rows(for: text, allowsChromiumSchemes: query.resolver.urlResolver.allowsChromiumSchemes) {
            candidates.append((page, BrowserHistoryRanker.dedupeKey(for: page.url), query.sources.count, page.inlineCompletable))
        }
        candidates.sort { lhs, rhs in
            if lhs.row.score != rhs.row.score { return lhs.row.score > rhs.row.score }
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.row.url.absoluteString < rhs.row.url.absoluteString
        }
        var seen = Set<String>()
        if let typed, typed.kind == .navigate { seen.insert(BrowserHistoryRanker.dedupeKey(for: typed.url)) }
        var seenTabs: Set<String> = []
        var topAllowsInline: Bool?
        for candidate in candidates where result.count < query.maxRows {
            let fresh = candidate.row.kind == .switchToTab ? seenTabs.insert(candidate.key).inserted : seen.insert(candidate.key).inserted
            guard fresh else { continue }
            var chosen = candidate.row
            chosen.inlineCompletable = false
            if topAllowsInline == nil { topAllowsInline = candidate.inline }
            result.append(chosen)
        }
        let top = leading
        if query.inlineAutocomplete, topAllowsInline == true, result.indices.contains(top) {
            result[top].inlineCompletable = true
        }
        return result
    }

    /// The what-you-typed row: the URL the text resolves to, or a search
    /// for it. Enter picks it when nothing is selected.
    public static func primary(for text: String, resolver: OmniboxResolver) -> BrowserSuggestion? {
        var row: BrowserSuggestion
        switch resolver.destination(for: text) {
        case .url(let url):
            row = BrowserSuggestion(kind: .navigate, title: BrowserURLDisplay.displayText(for: url), detail: "", url: url, score: 1000)
        case .search(let query, let url):
            row = BrowserSuggestion(kind: .search, title: query, detail: Strings.searchWith(engine: resolver.searchEngine.name),
                                    url: url, score: 1000)
        case nil:
            return nil
        }
        row.inlineCompletable = false
        row.isWhatYouTyped = true
        return row
    }

    /// The search row under an intranet address (`go/gday`, `wiki`), so a
    /// word that is not a host on this network is one pick away.
    static func intranetSearch(for text: String, resolver: OmniboxResolver) -> BrowserSuggestion? {
        guard let alternative = resolver.intranetSearchAlternative(for: text) else { return nil }
        var row = BrowserSuggestion(kind: .search, title: alternative.query, detail: Strings.searchWith(engine: resolver.searchEngine.name),
                                    url: alternative.url, score: 999)
        row.inlineCompletable = false
        row.isWhatYouTyped = true
        return row
    }

    /// `local` (phase A, what-you-typed first) with rows of the App's other
    /// local providers, one row per page (the higher score wins; local rows
    /// win ties), at most `maxRows`.
    public static func merging(_ local: [BrowserSuggestion], _ extra: [BrowserSuggestion], maxRows: Int) -> [BrowserSuggestion] {
        guard !extra.isEmpty else { return local }
        let hasPrimary = local.first.map { $0.kind == .navigate || $0.kind == .search } ?? false
        var result = hasPrimary ? [local[0]] : []
        let ranked = (Array(local.dropFirst(hasPrimary ? 1 : 0)) + extra).enumerated().sorted { lhs, rhs in
            lhs.element.score != rhs.element.score ? lhs.element.score > rhs.element.score : lhs.offset < rhs.offset
        }.map(\.element)
        var seen = Set<String>()
        if let first = result.first, first.kind == .navigate { seen.insert(BrowserHistoryRanker.dedupeKey(for: first.url)) }
        var seenTabs: Set<String> = []
        for row in ranked where result.count < maxRows {
            let key = BrowserHistoryRanker.dedupeKey(for: row.url)
            let fresh = row.kind == .switchToTab ? seenTabs.insert(key).inserted : seen.insert(key).inserted
            if fresh { result.append(row) }
        }
        return result
    }

    /// Recent local rows shown immediately when the omnibar takes focus with no typed query: history by recency first,
    /// then bookmarks and other open tabs to fill up to `query.maxRows`. Never inline-completable.
    private static func zeroPrefixRows(for query: OmniboxLocalQuery, history: OmniboxQuickIndex,
                                       bookmarks: OmniboxQuickIndex, tabs: OmniboxQuickIndex,
                                       tabKeys: [String: [String]]) -> [BrowserSuggestion] {
        guard query.maxRows > 0 else { return [] }
        var result: [BrowserSuggestion] = []
        var seen = Set<String>()
        var seenTabs = Set<String>()
        if query.sources.contains(.history) {
            for match in history.recent(now: query.now, limit: query.maxRows) where result.count < query.maxRows {
                guard seen.insert(match.key).inserted else { continue }
                var chosen = Self.row(match, kind: .history)
                chosen.inlineCompletable = false
                result.append(chosen)
            }
        }
        if query.sources.contains(.bookmarks), result.count < query.maxRows {
            for match in bookmarks.recent(now: query.now, limit: bookmarkLimit) where result.count < query.maxRows {
                guard seen.insert(match.key).inserted else { continue }
                var chosen = Self.row(match, kind: .bookmark)
                chosen.inlineCompletable = false
                result.append(chosen)
            }
        }
        if query.sources.contains(.tabs), result.count < query.maxRows {
            var offered = 0
            for match in tabs.recent(now: query.now, limit: tabLimit + (query.excludedTab == nil ? 0 : 1))
                where offered < tabLimit && result.count < query.maxRows {
                guard let key = tabKeys[match.key]?.first(where: { $0 != query.excludedTab }),
                      seenTabs.insert(match.key).inserted,
                      !seen.contains(match.key) else { continue }
                var tab = Self.row(match, kind: .switchToTab)
                tab.detail = Strings.switchToTab
                tab.tabKey = key
                tab.inlineCompletable = false
                result.append(tab)
                offered += 1
            }
        }
        return result
    }

    private static func row(_ match: OmniboxQuickMatch, kind: BrowserSuggestion.Kind) -> BrowserSuggestion {
        let title = match.row.title.flatMap { $0.isEmpty ? nil : $0 } ?? match.display
        return BrowserSuggestion(kind: kind, title: title, detail: match.display, url: match.row.url, score: match.score)
    }
}

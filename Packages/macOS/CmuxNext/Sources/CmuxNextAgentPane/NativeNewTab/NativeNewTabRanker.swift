/// Picks the native New Tab page's dropdown rows for the typed text (``NativeNewTabRow``).
///
/// Pure and synchronous: it reads only the page's omnibar lists, so a keystroke
/// costs one pass over them and no I/O. Empty text lists where you can go (open
/// tabs, then workspaces). Typed text leads with what Return does for the selected
/// kind, then the open tabs, workspaces, visited pages, bookmarks and Commands palette actions
/// that match, best match first.
///
/// ```swift
/// let rows = NativeNewTabRanker().rows(for: "side", kind: .agent, omnibar: page.omnibar)
/// ```
public nonisolated struct NativeNewTabRanker: Sendable {
    /// The most rows the dropdown shows.
    public var limit: Int
    /// The most open tabs and workspaces the empty field lists.
    public var emptyLimit: Int

    /// Creates a ranker.
    /// - Parameters:
    ///   - limit: The most rows the dropdown shows (9, as the web page).
    ///   - emptyLimit: The most rows the empty field lists.
    public init(limit: Int = 9, emptyLimit: Int = 6) {
        self.limit = limit
        self.emptyLimit = emptyLimit
    }

    /// Empty-query rows (open tabs, then workspaces, up to ``emptyLimit``) without mapping unused entries.
    func emptyRows(omnibar: AgentPaneOmnibar) -> [NativeNewTabRow] {
        guard emptyLimit > 0 else { return [] }
        var out: [NativeNewTabRow] = []
        out.reserveCapacity(min(emptyLimit, omnibar.tabs.count + omnibar.workspaces.count))
        for tab in omnibar.tabs {
            out.append(.tab(tab))
            if out.count == emptyLimit { return out }
        }
        for workspace in omnibar.workspaces {
            out.append(.workspace(workspace))
            if out.count == emptyLimit { return out }
        }
        return out
    }

    /// The rows for `text` typed with `kind` selected. With `sources`, the chats the text finds and
    /// the agent starts it asks for list too (the web page's sections): an agent named with a folder
    /// ("codex cmux") leads above Ask while no tab or workspace has the text's exact name; else the
    /// rows go open tabs and workspaces, chats, starts, then pages and actions, each section keeping
    /// a row while the limit lets it.
    public func rows(for text: String, kind: AgentPaneTabKind, omnibar: AgentPaneOmnibar,
                     sources: NativeNewTabSources = NativeNewTabSources(agents: [])) -> [NativeNewTabRow] {
        rows(for: text, kind: kind, omnibar: omnibar, sources: sources, index: nil)
    }

    /// Ranked rows using an optional pre-folded ``NativeNewTabIndex`` built for the same `(omnibar, sources)`.
    func rows(for text: String, kind: AgentPaneTabKind, omnibar: AgentPaneOmnibar,
              sources: NativeNewTabSources, index: NativeNewTabIndex?) -> [NativeNewTabRow] {
        let query = NativeNewTabText.trimWhitespacesAndNewlines(text)
        guard !query.isEmpty else { return emptyRows(omnibar: omnibar) }

        let lead: NativeNewTabRow = switch kind {
        case .agent: .ask(query)
        case .terminal: .run(query)
        case .browser: .open(query)
        }

        let needle = NativeNewTabNeedle(trimmedQuery: query)
        let activeIndex = needle.isSafeASCII ? index : nil

        var starts = sources.startRows(trimmed: query, needle: needle, index: activeIndex)
        // An exact tab or workspace name keeps Return ("codex" the workspace, not Codex's start).
        if starts.named {
            if kind != .agent || Self.hasExactPlaceName(needle: needle, omnibar: omnibar, index: activeIndex) {
                starts.named = false
            }
        }
        let named = starts.named ? starts.rows.map(NativeNewTabRow.start) : []
        let unnamed = starts.named ? [] : starts.rows.prefix(NativeNewTabSources.maximumUnnamedStarts).map(NativeNewTabRow.start)
        let room = max(0, limit - 1 - named.count)

        guard room > 0 else {
            var out = named
            out.append(lead)
            return out
        }

        let chats = sources.chatRows(needle: needle, index: activeIndex).map(NativeNewTabRow.chat)

        if chats.isEmpty && unnamed.isEmpty {
            let ranked = Self.collectMerged(needle: needle, kind: kind, omnibar: omnibar, index: activeIndex, room: room)
            var out: [NativeNewTabRow] = []
            out.reserveCapacity(named.count + 1 + ranked.count)
            out.append(contentsOf: named)
            out.append(lead)
            out.append(contentsOf: ranked)
            return out
        }

        let places = Self.collectPlaces(needle: needle, omnibar: omnibar, index: activeIndex, room: room)
        let others = Self.collectOthers(needle: needle, kind: kind, omnibar: omnibar, index: activeIndex, room: room)
        let rest = Self.share([places, chats, Array(unnamed), others], room: room)
        var out: [NativeNewTabRow] = []
        out.reserveCapacity(named.count + 1 + rest.count)
        out.append(contentsOf: named)
        out.append(lead)
        out.append(contentsOf: rest)
        return out
    }

    /// Up to `room` rows from `sections`, taken one per section in turn, listed section by section.
    static func share(_ sections: [[NativeNewTabRow]], room: Int) -> [NativeNewTabRow] {
        var counts = Array(repeating: 0, count: sections.count)
        var taken = 0
        var more = true
        while more, taken < room {
            more = false
            for index in sections.indices where taken < room && counts[index] < sections[index].count {
                counts[index] += 1
                taken += 1
                more = true
            }
        }
        return sections.indices.flatMap { sections[$0].prefix(counts[$0]) }
    }

    /// How well `query` matches one of `texts`: 3 for a prefix, 2 for a word start, 1 for a
    /// match inside a word (3+ characters only), 0 for none. The web page's `matchScore`.
    static func score(_ query: String, _ texts: [String?]) -> Int {
        let needle = NativeNewTabNeedle(trimmedQuery: query)
        guard !needle.isEmpty else { return 0 }
        var best = 0
        for case let text? in texts {
            let s = NativeNewTabText.matchScore(needle, in: text, minScore: best + 1)
            if s == 3 { return 3 }
            if s > best { best = s }
        }
        return best
    }

    // MARK: - Bucketed, zero-sort top-K collection

    enum Category {
        case tabs
        case workspaces
        case bookmarks
        case history
        case actions
    }

    struct CategoryBuckets {
        let category: Category
        var b3: [Int] = []
        var b2: [Int] = []
        var b1: [Int] = []
    }

    static func hasExactPlaceName(needle: NativeNewTabNeedle, omnibar: AgentPaneOmnibar, index: NativeNewTabIndex?) -> Bool {
        if let index {
            return index.bytes.withUnsafeBufferPointer { hayBuf in
                needle.asciiBytes.withUnsafeBufferPointer { nBuf in
                    guard let nBase = nBuf.baseAddress else { return false }
                    let nLen = needle.charCount
                    let hayBase = hayBuf.baseAddress
                    for ws in index.workspaces {
                        if index.spanEquals(ws.name, needle: needle, nBase: nBase, nLen: nLen, hayBuf: hayBase) { return true }
                    }
                    for tab in index.tabs {
                        if index.spanEquals(tab.title, needle: needle, nBase: nBase, nLen: nLen, hayBuf: hayBase) { return true }
                    }
                    return false
                }
            }
        }
        for workspace in omnibar.workspaces where NativeNewTabText.equalsFolded(needle, workspace.name) {
            return true
        }
        for tab in omnibar.tabs where NativeNewTabText.equalsFolded(needle, tab.title) {
            return true
        }
        return false
    }

    static func collectMerged(needle: NativeNewTabNeedle, kind: AgentPaneTabKind,
                              omnibar: AgentPaneOmnibar, index: NativeNewTabIndex?, room: Int) -> [NativeNewTabRow] {
        let order: [Category] = kind == .browser
            ? [.tabs, .workspaces, .bookmarks, .history, .actions]
            : [.tabs, .workspaces, .actions, .bookmarks, .history]
        return collectCategories(order, needle: needle, omnibar: omnibar, index: index, room: room)
    }

    static func collectPlaces(needle: NativeNewTabNeedle, omnibar: AgentPaneOmnibar,
                              index: NativeNewTabIndex?, room: Int) -> [NativeNewTabRow] {
        collectCategories([.tabs, .workspaces], needle: needle, omnibar: omnibar, index: index, room: room)
    }

    static func collectOthers(needle: NativeNewTabNeedle, kind: AgentPaneTabKind,
                              omnibar: AgentPaneOmnibar, index: NativeNewTabIndex?, room: Int) -> [NativeNewTabRow] {
        let order: [Category] = kind == .browser
            ? [.bookmarks, .history, .actions]
            : [.actions, .bookmarks, .history]
        return collectCategories(order, needle: needle, omnibar: omnibar, index: index, room: room)
    }

    static func collectCategories(_ categories: [Category], needle: NativeNewTabNeedle,
                                  omnibar: AgentPaneOmnibar, index: NativeNewTabIndex?, room: Int) -> [NativeNewTabRow] {
        guard room > 0 else { return [] }
        var total3 = 0
        var total2 = 0
        var total1 = 0
        var results: [CategoryBuckets] = []
        results.reserveCapacity(categories.count)

        if let index {
            index.bytes.withUnsafeBufferPointer { hayBuf in
                needle.asciiBytes.withUnsafeBufferPointer { nBuf in
                    guard let nBase = nBuf.baseAddress else { return }
                    let nLen = needle.charCount
                    let firstByte = needle.firstByte
                    let allowSub = needle.allowSubstring
                    let hayBase = hayBuf.baseAddress

                    for category in categories {
                        if total3 >= room { break }
                        let buckets = scanIndexed(
                            category: category, index: index, needle: needle,
                            nBase: nBase, nLen: nLen, firstByte: firstByte, allowSub: allowSub, hayBase: hayBase,
                            room: room, total3: total3, total2: total2, total1: total1
                        )
                        total3 += buckets.b3.count
                        total2 += buckets.b2.count
                        total1 += buckets.b1.count
                        results.append(buckets)
                    }
                }
            }
        } else {
            for category in categories {
                if total3 >= room { break }
                let buckets = scanCold(
                    category: category, omnibar: omnibar, needle: needle,
                    room: room, total3: total3, total2: total2, total1: total1
                )
                total3 += buckets.b3.count
                total2 += buckets.b2.count
                total1 += buckets.b1.count
                results.append(buckets)
            }
        }

        return materialize(results, omnibar: omnibar, room: room)
    }

    static func materialize(_ results: [CategoryBuckets], omnibar: AgentPaneOmnibar, room: Int) -> [NativeNewTabRow] {
        var out: [NativeNewTabRow] = []
        out.reserveCapacity(room)

        @inline(__always)
        func emit(_ category: Category, _ indices: [Int]) -> Bool {
            for idx in indices {
                switch category {
                case .tabs: out.append(.tab(omnibar.tabs[idx]))
                case .workspaces: out.append(.workspace(omnibar.workspaces[idx]))
                case .history: out.append(.page(omnibar.history[idx]))
                case .bookmarks: out.append(.bookmark(omnibar.bookmarks[idx]))
                case .actions: out.append(.action(omnibar.actions[idx]))
                }
                if out.count == room { return true }
            }
            return false
        }

        for r in results where !r.b3.isEmpty { if emit(r.category, r.b3) { return out } }
        for r in results where !r.b2.isEmpty { if emit(r.category, r.b2) { return out } }
        for r in results where !r.b1.isEmpty { if emit(r.category, r.b1) { return out } }
        return out
    }
}

public import Foundation

/// One row of Search Tabs before it becomes a palette item: its section,
/// the text it shows and the text it matches. Pure data.
public nonisolated struct TabSearchRow: Sendable, Hashable {
    public var entry: TabSearchEntry
    public var section: TabSearchSection
    public var title: String
    public var subtitle: String?
    public var accessory: String?
    /// Matched after the title: URL, full directory, process, workspace,
    /// machine and kind.
    public var keywords: [String]
    /// Ranking boost for a typed query: recent tabs win ties.
    public var rankBias: Int
    /// Listed before the user types (older closed tabs only match a query).
    public var isVisibleWhenQueryEmpty: Bool
}

/// A titled group of Search Tabs rows. `order` keeps open tabs above closed
/// ones for every query (`PalettePageSpec.keepsSectionOrder`).
public nonisolated struct TabSearchSection: Sendable, Hashable {
    public var id: String
    public var title: String
    public var order: Int

    public static let closedOrder = 1_000_000
}

/// Builds the Search Tabs rows from entries (pure; the provider, the
/// control method and the tests share it).
///
/// Open tabs come first. `recent` and `compact` list them by last use with
/// the current tab on top (the page then selects the second row, so Return
/// switches back to the previous tab); `grouped` lists them by window and
/// workspace in layout order. Recently closed tabs follow, newest first:
/// `closedListed` of them before the user types, up to `closedSearchable`
/// for a query.
public nonisolated enum TabSearchPlan {
    public static let closedListed = 10
    public static let closedListedCompact = 5
    public static let closedSearchable = 50
    /// Ranking boost of the most recently used tab; each older tab gets
    /// `recencyStep` less, down to zero.
    public static let recencyBoost = 16
    public static let recencyStep = 2

    public static func rows(_ entries: [TabSearchEntry], style: TabSearchStyle, now: Date,
                            relativeFormatter: RelativeDateTimeFormatter? = nil) -> [TabSearchRow] {
        // Ids are unique per kind of row; a repeat (two machines reusing an
        // id) keeps its first entry rather than listing a row twice.
        var seenOpen = Set<String>()
        var seenClosed = Set<String>()
        var open: [TabSearchEntry] = []
        var closedAll: [TabSearchEntry] = []
        seenOpen.reserveCapacity(entries.count)
        open.reserveCapacity(entries.count)
        for entry in entries {
            if entry.isClosed {
                if seenClosed.insert(entry.id).inserted { closedAll.append(entry) }
            } else if seenOpen.insert(entry.id).inserted {
                open.append(entry)
            }
        }
        closedAll.sort(by: newestFirst)
        let closedCount = min(closedAll.count, closedSearchable)
        let byRecency = open.sorted(by: mostRecentFirst)
        var rows: [TabSearchRow] = []
        rows.reserveCapacity(byRecency.count + closedCount)
        let openSection = TabSearchSection(id: "tabSearch.open", title: PaletteStrings.tabSearchOpenSection, order: 0)
        switch style {
        case .recent, .compact:
            for (rank, entry) in byRecency.enumerated() {
                rows.append(row(entry, section: openSection, style: style, rank: rank, now: now))
            }
        case .grouped:
            var rankOf: [String: Int] = [:]
            rankOf.reserveCapacity(byRecency.count)
            for (rank, entry) in byRecency.enumerated() { rankOf[entry.id] = rank }
            var groupSections: [String: TabSearchSection] = [:]
            open.sort { $0.order < $1.order }
            for entry in open {
                let key = groupKey(entry)
                let section: TabSearchSection
                if let cached = groupSections[key] {
                    section = cached
                } else {
                    let created = TabSearchSection(id: "tabSearch.group.\(key)", title: groupTitle(entry), order: groupSections.count)
                    groupSections[key] = created
                    section = created
                }
                rows.append(row(entry, section: section, style: style, rank: rankOf[entry.id] ?? 0, now: now))
            }
        }
        let closedSection = TabSearchSection(id: "tabSearch.closed", title: PaletteStrings.tabSearchClosedSection,
                                             order: TabSearchSection.closedOrder)
        let listed = style == .compact ? closedListedCompact : closedListed
        let closedFormatter = closedCount == 0 ? nil : (relativeFormatter ?? cachedRelativeFormatter())
        for index in 0..<closedCount {
            var closedRow = row(closedAll[index], section: closedSection, style: style, rank: index, now: now, relativeFormatter: closedFormatter)
            closedRow.rankBias = 0
            closedRow.isVisibleWhenQueryEmpty = index < listed
            rows.append(closedRow)
        }
        return rows
    }

    /// The row the page selects before the user types: the second one when
    /// the first is the current tab and another open tab follows.
    public static func emptyQuerySelection(_ rows: [TabSearchRow]) -> Int {
        guard rows.first?.entry.isCurrent == true else { return 0 }
        var openCount = 0
        for row in rows where !row.entry.isClosed {
            openCount += 1
            if openCount > 1 { return 1 }
        }
        return 0
    }

    // MARK: Ordering

    static func mostRecentFirst(_ lhs: TabSearchEntry, _ rhs: TabSearchEntry) -> Bool {
        if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
        switch (lhs.lastUsed, rhs.lastUsed) {
        case let (l?, r?) where l != r: return l > r
        case (.some, nil): return true
        case (nil, .some): return false
        default: return lhs.order < rhs.order
        }
    }

    static func newestFirst(_ lhs: TabSearchEntry, _ rhs: TabSearchEntry) -> Bool {
        let l = lhs.lastUsed ?? .distantPast
        let r = rhs.lastUsed ?? .distantPast
        return l != r ? l > r : lhs.order < rhs.order
    }

    // MARK: Row text

    static func row(_ entry: TabSearchEntry, section: TabSearchSection, style: TabSearchStyle, rank: Int, now: Date,
                    relativeFormatter: RelativeDateTimeFormatter? = nil) -> TabSearchRow {
        let place = placeText(entry, short: style == .compact)
        var subtitleParts: [String] = []
        if let place { subtitleParts.append(place) }
        if style == .recent, let workspace = entry.workspaceTitle, !workspace.isEmpty { subtitleParts.append(workspace) }
        if style != .compact {
            if let machine = entry.machine { subtitleParts.append(machine) }
            if style == .recent, let window = entry.windowTitle { subtitleParts.append(window) }
        }
        let accessory: String? = switch entry.state {
        case .open(true, _): PaletteStrings.current
        case .open: style == .compact ? nil : entry.process
        case .closed(let closedAt): relative(closedAt, now: now, formatter: relativeFormatter)
        }
        var keywords: [String] = []
        if let url = entry.url { keywords.append(url) }
        if let cwd = entry.cwd { keywords.append(cwd) }
        if let process = entry.process { keywords.append(process) }
        if let workspace = entry.workspaceTitle { keywords.append(workspace) }
        if let machine = entry.machine { keywords.append(machine) }
        keywords.append(kindWord(entry.kind))
        return TabSearchRow(
            entry: entry, section: section, title: entry.title.isEmpty ? PaletteStrings.tabSearchUntitled : entry.title,
            subtitle: subtitleParts.isEmpty ? nil : subtitleParts.joined(separator: " · "), accessory: accessory,
            keywords: keywords, rankBias: max(0, recencyBoost - recencyStep * rank), isVisibleWhenQueryEmpty: true)
    }

    /// The site of a page or the folder of a terminal: `github.com`,
    /// `~/src/api` (`api` when short).
    /// Pure UTF-8 equivalent of `(path as NSString).lastPathComponent` (returns `path` if empty).
    static func lastPathComponentFast(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let utf8 = path.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 0x2F { break }
            end = prev
        }
        if end == utf8.startIndex { return "/" }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == 0x2F { break }
            start = prev
        }
        if start == utf8.startIndex && end == utf8.endIndex { return path }
        return String(path[start..<end])
    }

    static func placeText(_ entry: TabSearchEntry, short: Bool) -> String? {
        if let host = entry.host { return host }
        if let url = entry.url, !url.isEmpty { return url }
        guard let cwd = entry.cwd, !cwd.isEmpty else { return nil }
        if short {
            let name = lastPathComponentFast(cwd)
            return name.isEmpty ? cwd : name
        }
        return abbreviatePath(cwd)
    }

    static func groupKey(_ entry: TabSearchEntry) -> String {
        "\(entry.windowTitle ?? "")|\(entry.machine ?? "")|\(entry.workspaceID ?? "")"
    }

    static func groupTitle(_ entry: TabSearchEntry) -> String {
        let workspace = entry.workspaceTitle.flatMap { $0.isEmpty ? nil : $0 } ?? PaletteStrings.tabSearchUntitled
        return [entry.windowTitle, workspace, entry.machine].compactMap { $0 }.joined(separator: " · ")
    }

    static func kindWord(_ kind: TabSearchEntry.Kind) -> String {
        switch kind {
        case .terminal, .remoteTerminal: PaletteStrings.tabSearchKindTerminal
        case .browser: PaletteStrings.tabSearchKindBrowser
        case .other: PaletteStrings.tabKeyword
        }
    }

    private static let relativeFormatterFactory: @Sendable () -> RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        // "now" for a tab closed this second, never "in 0s".
        formatter.dateTimeStyle = .named
        return formatter
    }

    /// Builds a configured formatter callers may reuse across `rows(_:style:now:relativeFormatter:)` passes.
    public static func makeRelativeFormatter() -> RelativeDateTimeFormatter {
        relativeFormatterFactory()
    }

    private static func cachedRelativeFormatter() -> RelativeDateTimeFormatter {
        let dict = Thread.current.threadDictionary, key = "cmux.TabSearchPlan.relative"
        return (dict[key] as? RelativeDateTimeFormatter) ?? { let f = relativeFormatterFactory(); dict[key] = f; return f }()
    }

    static func relative(_ date: Date, now: Date, formatter: RelativeDateTimeFormatter? = nil) -> String {
        (formatter ?? cachedRelativeFormatter()).localizedString(for: min(date, now), relativeTo: now)
    }
}

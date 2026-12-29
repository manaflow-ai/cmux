import Foundation

/// The Updated card's change line as the React card picks it (webviews/src/pages/changelog
/// UpdateSurfaces.tsx `UpdatedCard`, updateSummary.ts, areas.ts, readableChange.ts and the parts of
/// model.ts they use), so the native card says exactly what the page's card says: the update's
/// changes bucketed by app area ("Sidebar: groups made by automation take a palette color, not
/// grey"), named areas first, a builder's line never leading. Pure: Foundation only, no state.
///
/// The patterns are the TypeScript ones, read by ICU (NSRegularExpression); lengths and cuts count
/// UTF-16 units as JavaScript does.
nonisolated enum UpdatedCardWording {
    // MARK: Areas (areas.ts)

    /// The areas people know, in the order a title is matched (`updates.area.<key>`).
    enum Area: String, CaseIterable, Sendable {
        case sidebar, newTab, composer, cloud, agentChat, home, tabs, terminal, browser, palette, settings, updates,
             keyboard, panes, windows

        var pattern: WordingPattern {
            switch self {
            case .sidebar: P.areaSidebar
            case .newTab: P.areaNewTab
            case .composer: P.areaComposer
            case .cloud: P.areaCloud
            case .agentChat: P.areaAgentChat
            case .home: P.areaHome
            case .tabs: P.areaTabs
            case .terminal: P.areaTerminal
            case .browser: P.areaBrowser
            case .palette: P.areaPalette
            case .settings: P.areaSettings
            case .updates: P.areaUpdates
            case .keyboard: P.areaKeyboard
            case .panes: P.areaPanes
            case .windows: P.areaWindows
            }
        }
    }

    /// The area a title (or, first, its subject's area label) names, else nil.
    static func areaOf(_ title: String, label: String? = nil) -> Area? {
        for text in [label, title] {
            guard let text, !text.isEmpty else { continue }
            if let hit = Area.allCases.first(where: { $0.pattern.test(text) }) { return hit }
        }
        return nil
    }

    // MARK: Summary (updateSummary.ts)

    /// One line of the card: a known area, else the category its changes share, and their phrases.
    struct Row: Equatable, Sendable {
        var area: Area?
        var category: UpdateHighlights.Category?
        var phrases: [String]
        /// Each phrase's change in full, same order and case: the card's line shows this.
        var full: [String]
    }

    struct Summary: Equatable, Sendable {
        var rows: [Row]
        /// User-visible changes not listed.
        var more: Int
    }

    struct Change: Equatable, Sendable {
        var title: String
        var category: UpdateHighlights.Category
        var area: Area?
        /// The commit subject the title came from, for its own casing.
        var raw: String?
    }

    static let rowLimit = 3
    static let phraseLimit = 2
    static let phraseLength = 48
    static let genericEntryID = "fixes-and-improvements"

    /// The change as it reads after "Sidebar:": its first clause when long, cased as its subject wrote it.
    static func phrase(_ change: Change, english: Bool) -> String? {
        shortTitle(change.title, limit: phraseLength).map { cased($0, change, english: english) }
    }

    static func cased(_ text: String, _ change: Change, english: Bool) -> String {
        let lower = lowerFirst(text)
        if let raw = change.raw { return raw.contains(lower) ? lower : text }
        return english && UpdatedCardWordingFastPath.isPlainWordStart(text) ? lower : text
    }

    /// The change in full, cased as its phrase `short`, without a closing period.
    static func fullPhrase(_ change: Change, short: String) -> String {
        let whole = UpdatedCardWordingFastPath.stripTrailingDots(trim(change.title))
        let s = String(short.prefix(1)), w = String(whole.prefix(1))
        let lowered = s != w && s == w.lowercased()
        return lowered ? lowerFirst(whole) : whole
    }

    static func category(ofGroup group: String) -> UpdateHighlights.Category {
        group == "new" ? .new : group == "fixed" ? .fixed : .improved
    }

    /// The rows: named areas first, then by how many changes each has, then newest first.
    static func summarize(_ changes: [Change], language: String, unlisted: Int = 0) -> Summary {
        let english = language == "en" || language.hasPrefix("en-")
        // A line only a builder reads never leads the card; it still counts in "+N more".
        let plain = changes.compactMap { change -> Change? in
            guard let said = plainChange(change.title, detail: nil, language: language, past: false) else { return nil }
            if said.title == change.title { return change }
            return Change(title: said.title, category: change.category, area: change.area, raw: nil)
        }
        var keys: [String] = []
        var buckets: [String: (row: Row, changes: [Change], first: Int)] = [:]
        for (index, change) in plain.enumerated() {
            let key = change.area.map(\.rawValue) ?? "category:\(change.category.rawValue)"
            if buckets[key] == nil {
                keys.append(key)
                let row = change.area.map { Row(area: $0, category: nil, phrases: [], full: []) }
                    ?? Row(area: nil, category: change.category, phrases: [], full: [])
                buckets[key] = (row, [], index)
            }
            buckets[key]?.changes.append(change)
        }
        let ordered = keys.compactMap { buckets[$0] }.sorted { a, b in
            let an = a.row.area == nil ? 1 : 0, bn = b.row.area == nil ? 1 : 0
            if an != bn { return an < bn }
            if a.changes.count != b.changes.count { return a.changes.count > b.changes.count }
            return a.first < b.first
        }
        var rows: [Row] = []
        var listed = 0
        for bucket in ordered {
            if rows.count == rowLimit { break }
            let picked = bucket.changes.compactMap { c -> (short: String, full: String)? in
                guard let short = phrase(c, english: english) else { return nil }
                return (short, fullPhrase(c, short: short))
            }.prefix(phraseLimit)
            if picked.isEmpty { continue }
            var row = bucket.row
            row.phrases = picked.map { $0.short }
            row.full = picked.map { $0.full }
            rows.append(row)
            listed += row.phrases.count
        }
        return Summary(rows: rows, more: changes.count + unlisted - listed)
    }

    /// Whether `id`/`title` is the generic "Fixes and improvements" entry.
    static func isGenericEntry(id: String, title: String) -> Bool {
        id == genericEntryID && tidyTitle(title).lowercased() == "fixes and improvements"
    }

    /// A build's reviewed changes: its What's New entries (not the summary-made ones, nor the generic
    /// entry) and the highlights they do not carry.
    static func curatedChanges(_ notes: ReleaseNotes, language: String) -> [Change] {
        var changes: [Change] = []
        var ids = Set<String>()
        for entry in notes.whatsNew?.entries ?? [] {
            if entry.id.hasPrefix("summary-") { continue }
            if isGenericEntry(id: entry.id, title: localized(entry.title, "en")) { continue }
            ids.insert(entry.id)
            let title = tidyTitle(localized(entry.title, language))
            changes.append(Change(title: title, category: UpdateHighlights.Category(rawValue: entry.category.rawValue) ?? .new,
                                  area: areaOf(title)))
        }
        for highlight in notes.highlights where !ids.contains(highlight.id) {
            let title = tidyTitle(highlight.title)
            changes.append(Change(title: title, category: highlight.category.flatMap(UpdateHighlights.Category.init(rawValue:)) ?? .new,
                                  area: areaOf(title)))
        }
        return changes
    }

    /// The summary of an update's builds (`notes` newest first), each change once.
    static func summarizeUpdate(_ notes: [ReleaseNotes], language: String) -> Summary {
        var changes: [Change] = []
        var seen = Set<String>()
        func add(_ change: Change) {
            if seen.insert(change.title.lowercased()).inserted { changes.append(change) }
        }
        for build in notes {
            let curated = curatedChanges(build, language: language)
            if !curated.isEmpty {
                curated.forEach(add)
                continue
            }
            let items = changeItems(build).map {
                Item(title: $0.title, raw: $0.title, label: changeArea($0.title), pr: $0.pr, isInternal: $0.isInternal,
                     description: $0.description)
            }
            for item in readableChanges(items).changes {
                let group = readableChange(item.raw).group
                add(Change(title: item.title, category: category(ofGroup: group.rawValue), area: areaOf(item.title, label: item.label),
                           raw: item.raw))
            }
        }
        return summarize(changes, language: language)
    }

    /// The summary of what the host sent for the installed build alone, when the span's notes did not load.
    static func summarizeHighlights(_ data: UpdateHighlights) -> Summary {
        let items = (data.items + (data.rest ?? [])).filter { !isGenericEntry(id: $0.id, title: $0.title) }
        let changes = items.map { Change(title: $0.title, category: $0.category, area: areaOf($0.title)) }
        return summarize(changes, language: data.language, unlisted: max(0, data.moreCount - (data.rest?.count ?? 0)))
    }

}

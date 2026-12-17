public import Foundation

/// The native sidebar update surfaces' words (`UpdatedCardIsland`, `UpdatedNotesIsland`,
/// `UpdateReadyHighlightsIsland`), from an `UpdateHighlights` snapshot and the span's verified
/// release notes: "Updated to Nightly", the top change's line ("Sidebar: …", worded as the React
/// card words it: ``UpdatedCardWording``), the popover's rows, and the staged update's version span
/// and change list.
public nonisolated struct UpdatedCardText: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        /// The change's group (`new`, `fixed`, …): What's New opens at it.
        public var group: String
        public var area: String
        public var title: String
        public var summary: String?
        public var pr: URL?
    }

    /// "Updated to Nightly", or "Updated to Nightly in the background" after an automatic relaunch.
    public var headline: String
    /// The part of ``headline`` that names the build (a click copies ``version``).
    public var name: String
    public var version: String
    /// The running version before this update when different from ``version``.
    public var fromVersion: String?
    /// Short display version for ``version`` ("nightly 3845050" for nightlies, else ``version``).
    public var shortVersion: String
    /// Short display version for ``fromVersion`` when present.
    public var shortFromVersion: String?
    /// The top change's area label ("Sidebar:", else its group, "Fixed:"); nil when the line is a fallback.
    public var area: String?
    /// The second line, as the React card says it (UpdateSurfaces.tsx `UpdatedCard`): the first row of the
    /// update's summary in full, else "Maintenance and fixes" when the span's notes loaded with nothing
    /// a person would notice, else "What's new in this build".
    public var line: String
    /// The popover's header ("Version 1.2.3 · 2026-11-30").
    public var versionLine: String
    public var changes: [Change]
    /// Extra changes not included in ``changes`` (older snapshots without `rest`).
    public var trailingMoreCount: Int
    /// Optional pull requests in this build (staged update popover).
    public var pullRequests: BuildPullRequests?
    public var whatsNew: String { UpdaterStrings.text("updater.updatedCard.whatsNew", "What's New") }
    public var otherBuilds: String { UpdaterStrings.text("updater.updatedCard.otherBuilds", "Other builds") }
    public var seeAllChanges: String { UpdaterStrings.seeAllChanges }
    public var releaseNotes: String { UpdaterStrings.releaseNotes }
    public var pullRequestsTitle: String { UpdaterStrings.pullRequestsTitle }
    public var pullRequestsOther: String { UpdaterStrings.pullRequestsOther }
    public var copied: String { UpdaterStrings.text("updater.updatedCard.copied", "Copied") }
    public var copyVersion: String { UpdaterStrings.format("updater.updatedCard.copyVersion", "Copy Version %@", version) }
    /// "+3 more" for the changes past the first `shown`; nil when every change shows.
    public func more(past shown: Int) -> String? {
        let extra = max(0, changes.count - shown) + trailingMoreCount
        return extra > 0 ? UpdaterStrings.format("updater.updatedCard.more", "+%@ more", String(extra)) : nil
    }
    /// "+N more" for trailing unexpanded changes when `rest` was absent.
    public var trailingMore: String? {
        trailingMoreCount > 0 ? UpdaterStrings.format("updater.updatedCard.more", "+%@ more", String(trailingMoreCount)) : nil
    }

    /// - Parameters:
    ///   - span: the verified notes of every build the update spans, newest first
    ///     (``spanBuilds(in:of:)``); their readable changes lead, and the host's items follow each once.
    ///   - spanLoaded: the span's notes finished loading (an empty `span` then means no build to read):
    ///     the line words the span, and says "Maintenance and fixes" when nothing in it is readable.
    public init(_ highlights: UpdateHighlights, background: Bool, span: [ReleaseNotes] = [], spanLoaded: Bool = false) {
        version = highlights.version
        fromVersion = !highlights.fromVersion.isEmpty && highlights.fromVersion != highlights.version ? highlights.fromVersion : nil
        shortVersion = Self.cardVersion(highlights.version)
        shortFromVersion = fromVersion.map(Self.cardVersion)
        name = Self.cardName(highlights.version)
        headline = background
            ? UpdaterStrings.format("updater.updatedCard.updatedBehind", "Updated to %@ in the background", name)
            : UpdaterStrings.format("updater.updatedCard.updatedTo", "Updated to %@", name)
        let all = highlights.items + (highlights.rest ?? [])
        let host = all.map { Change(group: $0.category.rawValue, area: Self.area($0.category), title: $0.title, summary: $0.summary, pr: $0.pr) }
        var seen = Set<String>()
        changes = (Self.spanChanges(span) + host).filter { seen.insert($0.title.lowercased()).inserted }
        trailingMoreCount = highlights.rest == nil ? max(0, highlights.moreCount) : 0
        pullRequests = highlights.pullRequests
        // The React card: `span ? summarizeUpdate(span, language) : summarizeHighlights(readableUpdate(data))`.
        // Only prefer the span when it actually loaded notes; an empty span (e.g. RC/Stable feeds without
        // signed notes) falls back to the host's highlights before showing "Maintenance and fixes".
        let useSpan = !span.isEmpty
        let summary = useSpan
            ? UpdatedCardWording.summarizeUpdate(span, language: Self.spanLanguage)
            : UpdatedCardWording.summarizeHighlights(UpdatedCardWording.readableUpdate(highlights))
        if let top = summary.rows.first, let said = top.full.first ?? top.phrases.first {
            area = UpdaterStrings.format("updater.updatedCard.areaLabel", "%@:", Self.rowLabel(top))
            line = said
        } else {
            area = nil
            line = spanLoaded
                ? UpdaterStrings.text("updater.updatedCard.maintenance", "Maintenance and fixes")
                : UpdaterStrings.text("updater.updatedCard.whatsNewInBuild", "What's new in this build")
        }
        versionLine = highlights.date.map { UpdaterStrings.versionFrom(highlights.version, $0) } ?? highlights.version
    }

    /// The build name in the card's title ("Updated to …"): "Nightly" for nightlies,
    /// "2.0.0 RC" for release candidates (`2.0.0-rc.<digits>`), else the version itself.
    public static func cardName(_ version: String) -> String {
        if version.range(of: #"^[^-]+-nightly\.\d+$"#, options: .regularExpression) != nil {
            return UpdaterStrings.text("updater.updatedCard.nightly", "Nightly")
        }
        if let dash = version.range(of: #"-rc\.\d+$"#, options: .regularExpression) {
            let core = version[..<dash.lowerBound]
            if !core.isEmpty { return "\(core) RC" }
        }
        return version
    }

    /// "1.0.0-nightly.3845050428001" reads "nightly 3845050"; "2.0.0-rc.4981855505301" reads
    /// "2.0.0 rc 4981855"; any other version reads as itself (matches ``UpdateChangelog/cardVersion(_:)``).
    public static func cardVersion(_ version: String) -> String {
        UpdateChangelog.cardVersion(version)
    }

    /// The language the span's notes are read in (the React card's `strings.language`): the person's
    /// first preferred language, as ``UpdateHighlights`` resolves the host's items.
    static var spanLanguage: String { Locale.preferredLanguages.first ?? "en" }

    /// A summary row's label (UpdateSurfaces.tsx `rowLabel`): its area, else its group.
    static func rowLabel(_ row: UpdatedCardWording.Row) -> String {
        row.area.map(areaName) ?? area(row.category ?? .improved)
    }

    /// An app area's name (`updates.area.<key>` in the page's catalog).
    static func areaName(_ area: UpdatedCardWording.Area) -> String {
        switch area {
        case .sidebar: UpdaterStrings.text("updater.updatedCard.area.sidebar", "Sidebar")
        case .newTab: UpdaterStrings.text("updater.updatedCard.area.newTab", "New Tab")
        case .composer: UpdaterStrings.text("updater.updatedCard.area.composer", "Composer")
        case .cloud: UpdaterStrings.text("updater.updatedCard.area.cloud", "Cloud")
        case .agentChat: UpdaterStrings.text("updater.updatedCard.area.agentChat", "Agent Chat")
        case .home: UpdaterStrings.text("updater.updatedCard.area.home", "Home")
        case .tabs: UpdaterStrings.text("updater.updatedCard.area.tabs", "Tabs")
        case .terminal: UpdaterStrings.text("updater.updatedCard.area.terminal", "Terminal")
        case .browser: UpdaterStrings.text("updater.updatedCard.area.browser", "Browser")
        case .palette: UpdaterStrings.text("updater.updatedCard.area.palette", "Command Palette")
        case .settings: UpdaterStrings.text("updater.updatedCard.area.settings", "Settings")
        case .updates: UpdaterStrings.text("updater.updatedCard.area.updates", "Updates")
        case .keyboard: UpdaterStrings.text("updater.updatedCard.area.keyboard", "Keyboard")
        case .panes: UpdaterStrings.text("updater.updatedCard.area.panes", "Panes")
        case .windows: UpdaterStrings.text("updater.updatedCard.area.windows", "Windows")
        }
    }

    static func area(_ category: UpdateHighlights.Category) -> String {
        switch category {
        case .new: UpdaterStrings.text("updater.updatedCard.new", "New")
        case .improved: UpdaterStrings.text("updater.updatedCard.improved", "Improved")
        case .fixed: UpdaterStrings.text("updater.updatedCard.fixed", "Fixed")
        case .security: UpdaterStrings.text("updater.updatedCard.security", "Security")
        }
    }
}

nonisolated extension UpdatedCardText {
    /// The readable changes of `notes` (newest build first): a build's reviewed highlights, else its
    /// short changelog, else its commits that are not tooling; the generic "Fixes and improvements"
    /// entry stays out.
    static func spanChanges(_ notes: [ReleaseNotes]) -> [Change] {
        notes.flatMap { build -> [Change] in
            let pr = { (n: Int?) in n.flatMap { URL(string: "https://github.com/manaflow-ai/cmux/pull/\($0)") } }
            let reviewed = build.highlights.filter { !isGeneric($0.title) }
            if !reviewed.isEmpty {
                return reviewed.map { change(category(of: $0.category), title: $0.title, summary: $0.body.isEmpty ? nil : $0.body, pr: nil) }
            }
            if let summary = build.summary?.filter({ !isGeneric($0.title) }), !summary.isEmpty {
                return summary.map { change(category(of: $0.group), title: $0.title, summary: $0.description, pr: nil) }
            }
            return build.changeItems.filter { $0.isInternal != true && !isGeneric($0.title) }.map {
                change($0.title.lowercased().hasPrefix("fix") ? .fixed : .improved, title: $0.title, summary: $0.description, pr: pr($0.pr))
            }
        }
    }

    /// The builds of `index` the update spans (after `from`, through `to`, by version), newest first.
    public static func spanBuilds(in index: [ReleaseNotesIndexEntry], of changelog: UpdateHighlights.Changelog) -> [String] {
        index.filter { (changelog.from.isEmpty || compare($0.shortVersion, changelog.from) > 0) && compare($0.shortVersion, changelog.to) <= 0 }
            .sorted { compare($0.shortVersion, $1.shortVersion) > 0 }
            .map(\.build)
    }

    /// Orders release versions as the page's `compareVersions` does (store.ts): the dotted numbers first, then a
    /// prerelease before its release ("2.0.0-nightly.9" < "2.0.0"), its parts numerically when both are numbers.
    static func compare(_ a: String, _ b: String) -> Int {
        func split(_ v: String) -> (core: [Int], pre: String?) {
            let dash = v.firstIndex(of: "-")
            let core = v[..<(dash ?? v.endIndex)].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
            return (core, dash.map { String(v[v.index(after: $0)...]) })
        }
        let x = split(a), y = split(b)
        for i in 0..<max(x.core.count, y.core.count) {
            let l = i < x.core.count ? x.core[i] : 0, r = i < y.core.count ? y.core[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        guard x.pre != y.pre else { return 0 }
        guard let xp = x.pre else { return 1 }
        guard let yp = y.pre else { return -1 }
        let px = xp.split(separator: ".", omittingEmptySubsequences: false), py = yp.split(separator: ".", omittingEmptySubsequences: false)
        for i in 0..<max(px.count, py.count) {
            guard i < px.count else { return -1 }
            guard i < py.count else { return 1 }
            let (s, t) = (px[i], py[i])
            if s == t { continue }
            if let n = Double(s), let m = Double(t) { return n < m ? -1 : 1 }
            return s < t ? -1 : 1
        }
        return 0
    }

    private static func category(of group: String?) -> UpdateHighlights.Category {
        switch group {
        case "fixed": .fixed
        case "improved", "changed": .improved
        case "security": .security
        default: .new
        }
    }

    private static func change(_ category: UpdateHighlights.Category, title: String, summary: String?, pr: URL?) -> Change {
        Change(group: category.rawValue, area: area(category), title: title, summary: summary, pr: pr)
    }

    private static func isGeneric(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespaces).lowercased() == "fixes and improvements"
    }
}

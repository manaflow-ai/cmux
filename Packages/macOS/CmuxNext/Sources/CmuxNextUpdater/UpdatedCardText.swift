public import Foundation

/// The native sidebar update surfaces' words (`UpdatedCardIsland`, `UpdatedNotesIsland`,
/// `UpdateReadyHighlightsIsland`), from an `UpdateHighlights` snapshot and the span's verified
/// release notes: "Updated to Nightly", the top change's line ("Fixed: …"), the popover's rows,
/// and the staged update's version span and change list.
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
    /// The top change's area label ("Fixed:"); nil when the line is a fallback.
    public var area: String?
    /// The second line: the top change, else "What's new in this build".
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

    /// - Parameter span: the verified notes of every build the update spans, newest first
    ///   (``spanBuilds(in:of:)``); their readable changes lead, and the host's items follow each once.
    public init(_ highlights: UpdateHighlights, background: Bool, span: [ReleaseNotes] = []) {
        version = highlights.version
        fromVersion = !highlights.fromVersion.isEmpty && highlights.fromVersion != highlights.version ? highlights.fromVersion : nil
        shortVersion = Self.cardVersion(highlights.version)
        shortFromVersion = fromVersion.map(Self.cardVersion)
        let nightly = highlights.version.range(of: #"^[^-]+-nightly\.\d+$"#, options: .regularExpression) != nil
        name = nightly ? UpdaterStrings.text("updater.updatedCard.nightly", "Nightly") : highlights.version
        headline = background
            ? UpdaterStrings.format("updater.updatedCard.updatedBehind", "Updated to %@ in the background", name)
            : UpdaterStrings.format("updater.updatedCard.updatedTo", "Updated to %@", name)
        let all = highlights.items + (highlights.rest ?? [])
        let host = all.map { Change(group: $0.category.rawValue, area: Self.area($0.category), title: $0.title, summary: $0.summary, pr: $0.pr) }
        var seen = Set<String>()
        changes = (Self.spanChanges(span) + host).filter { seen.insert($0.title.lowercased()).inserted }
        trailingMoreCount = highlights.rest == nil ? max(0, highlights.moreCount) : 0
        pullRequests = highlights.pullRequests
        if let top = changes.first {
            area = UpdaterStrings.format("updater.updatedCard.areaLabel", "%@:", top.area)
            line = top.title
        } else {
            area = nil
            line = UpdaterStrings.text("updater.updatedCard.whatsNewInBuild", "What's new in this build")
        }
        versionLine = highlights.date.map { UpdaterStrings.versionFrom(highlights.version, $0) } ?? highlights.version
    }

    /// "1.0.0-nightly.3845050428001" reads "nightly 3845050"; any other version reads as itself.
    public static func cardVersion(_ version: String) -> String {
        guard let range = version.range(of: #"-nightly\.(\d+)$"#, options: .regularExpression) else { return version }
        let suffix = version[range].dropFirst("-nightly.".count)
        return "nightly \(suffix.prefix(7))"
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

    /// Compares versions by their numbers in order ("0.63.0-nightly.20261128" < "0.63.0-nightly.20261129").
    static func compare(_ a: String, _ b: String) -> Int {
        let parts = { (v: String) in v.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? -1 : 1 }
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

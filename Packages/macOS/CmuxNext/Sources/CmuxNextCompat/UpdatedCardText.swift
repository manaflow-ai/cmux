public import Foundation

/// The native sidebar update surfaces' words (`UpdatedCardIsland`, `UpdatedNotesIsland`,
/// `UpdateReadyHighlightsIsland`), decoupled from `CmuxNextUpdater`.
public nonisolated struct UpdatedCardText: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        /// The change's group (`new`, `fixed`, …): What's New opens at it.
        public var group: String
        public var area: String
        public var title: String
        public var summary: String?
        public var pr: URL?

        public init(group: String, area: String, title: String, summary: String? = nil, pr: URL? = nil) {
            self.group = group
            self.area = area
            self.title = title
            self.summary = summary
            self.pr = pr
        }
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
    /// The second line, as the React card says it (UpdateSurfaces.tsx `UpdatedCard`).
    public var line: String
    /// The popover's header ("Version 1.2.3 · 2026-11-30").
    public var versionLine: String
    public var changes: [Change]
    /// Extra changes not included in ``changes`` (older snapshots without `rest`).
    public var trailingMoreCount: Int
    /// Optional pull requests in this build (staged update popover).
    public var pullRequests: BuildPullRequests?
    /// Localized "Copied" suffix shown briefly after clicking the version.
    public var copied: String
    /// Localized "Copy Version <version>" accessibility help.
    public var copyVersion: String

    public init(headline: String, name: String, version: String, fromVersion: String? = nil,
                shortVersion: String, shortFromVersion: String? = nil, area: String? = nil,
                line: String, versionLine: String, changes: [Change] = [],
                trailingMoreCount: Int = 0, pullRequests: BuildPullRequests? = nil,
                copied: String = "Copied", copyVersion: String? = nil) {
        self.headline = headline
        self.name = name
        self.version = version
        self.fromVersion = fromVersion
        self.shortVersion = shortVersion
        self.shortFromVersion = shortFromVersion
        self.area = area
        self.line = line
        self.versionLine = versionLine
        self.changes = changes
        self.trailingMoreCount = trailingMoreCount
        self.pullRequests = pullRequests
        self.copied = copied
        self.copyVersion = copyVersion ?? "Copy Version \(version)"
    }
}

/// Data source seam for `UpdatedCardIsland` so `CmuxNextUpdatedCard` does not depend on `CmuxNextUpdater`.
@MainActor
public protocol UpdatedCardDataSource: AnyObject {
    func start(onUpdate: @escaping @MainActor (UpdatedCardText?, Bool) -> Void)
    func cancel()
}

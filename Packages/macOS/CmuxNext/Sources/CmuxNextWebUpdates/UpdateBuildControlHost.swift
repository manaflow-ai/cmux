public import Foundation

/// One recent build of this app's nightly track as `updates.builds` answers it (`cmux nightly list`):
/// the Channels card's Nightly row plus each build's first change titles, so a person picking a
/// build to go back to sees what it holds.
nonisolated public struct RecentBuild: Equatable, Sendable {
    public var build: String
    public var version: String
    /// `YYYY-MM-DD`, as `notes/index.json` writes it.
    public var date: String
    public var commit: String?
    /// ``ChannelBuild/Health``'s raw value: promoted, held, pulled or pending.
    public var health: String
    public var pulledReason: String?
    public var installed: Bool
    public var kept: Bool
    /// ``UpdaterService/switchToBuild(_:)`` would take it: any build but the installed and pulled
    /// ones, on an app that switches builds.
    public var switchable: Bool
    /// The build's newest change titles (its signed notes), at most three.
    public var titles: [String]

    public init(build: String, version: String, date: String, commit: String?, health: String,
                pulledReason: String?, installed: Bool, kept: Bool, switchable: Bool, titles: [String]) {
        self.build = build
        self.version = version
        self.date = date
        self.commit = commit
        self.health = health
        self.pulledReason = pulledReason
        self.installed = installed
        self.kept = kept
        self.switchable = switchable
        self.titles = titles
    }
}

/// Typed rollback refusal message returned across module boundaries to `UpdateBuildControl`.
nonisolated public struct UpdateBuildRollbackRefusal: Error, Equatable, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }
}

/// Narrow surface of `UpdaterService` used by `UpdateBuildControl`, decoupling control routing
/// from `CmuxNextUpdater`.
@MainActor
public protocol UpdateBuildControlHost: AnyObject, Sendable {
    var runningBuild: String { get }
    var switchesBuilds: Bool { get }
    func rollbackBuild(to build: String?, checkOnly: Bool, stateDirectories: [URL?]) async throws -> String
    func recentBuilds(limit: Int) async -> [RecentBuild]
    func switchToBuild(_ build: String) async -> String?
}

import CmuxCore
import FeedFeature
import HomeFeature
import SwiftUI
import WorkspacesFeature

/// Which tab is selected.
public enum RootTab: String, Sendable, Hashable, CaseIterable {
    case home, workspaces, feed, settings
}

/// What the app shows at its root.
public enum RootDestination: Sendable, Hashable {
    /// The session is not known yet: the launch mark.
    case launching
    case welcome
    case shell(Account)
}

/// The app's root state: who is signed in, and the models of the signed-in shell.
///
/// It owns no screen logic. Each feature's model lives in that feature; this type creates them
/// from `Dependencies` when a session starts and drops them when it ends, so one account's data
/// never outlives its session.
@MainActor
@Observable
public final class AppModel {
    public private(set) var destination: RootDestination = .launching
    public private(set) var shell: ShellModel?

    public let dependencies: Dependencies
    private let initialTab: RootTab

    public init(dependencies: Dependencies, initialTab: RootTab = .home) {
        self.dependencies = dependencies
        self.initialTab = initialTab
    }

    /// Restores the session saved by an earlier launch.
    public func start() async {
        guard destination == .launching else { return }
        switch await dependencies.session.restore() {
        case .signedOut: destination = .welcome
        case let .signedIn(account): signedIn(account)
        }
    }

    public func signedIn(_ account: Account) {
        let shell = ShellModel(dependencies: dependencies)
        shell.tab = initialTab
        self.shell = shell
        destination = .shell(account)
    }

    public func signOut() async {
        await dependencies.session.signOut()
        shell = nil
        destination = .welcome
    }
}

/// The signed-in shell's state: the selected tab, the feature models, and the directory.
@MainActor
@Observable
public final class ShellModel {
    public var tab: RootTab = .home
    public var showsTeams = false
    public private(set) var teams: Loadable<[Team]> = .idle
    public private(set) var macs: Loadable<[Mac]> = .idle
    public var selectedTeamID: Team.ID?

    public let home: HomeModel
    public let workspaces: WorkspacesModel
    public let feed: FeedModel
    private let directory: DirectoryClient

    public init(dependencies: Dependencies) {
        home = HomeModel(client: dependencies.conversations)
        workspaces = WorkspacesModel(client: dependencies.workspaces, directory: dependencies.directory)
        feed = FeedModel(client: dependencies.feed)
        directory = dependencies.directory
    }

    public func loadDirectory() async {
        if teams.value == nil { teams = .loading }
        if macs.value == nil { macs = .loading }
        async let teams = Loadable.fetching(directory.teams)
        async let macs = Loadable.fetching(directory.macs)
        if let state = await teams {
            self.teams = state
            if selectedTeamID == nil { selectedTeamID = state.value?.first?.id }
        }
        if let state = await macs { self.macs = state }
    }

    /// How many of a team's Macs are online, for its presence dots.
    public func macs(in team: Team) -> [Mac] {
        (macs.value ?? []).filter { $0.teamID == team.id }
    }
}

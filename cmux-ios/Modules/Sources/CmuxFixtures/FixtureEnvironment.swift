import CmuxDomain
import Foundation
import Observation

/// The whole app on made-up data: previews, UI tests, the catalog and the offline demo.
///
/// `scenario` picks the state every screen starts in, so each state of each screen can be put on
/// screen on demand (launch argument `-cmux-fixture SCENARIO`).
@MainActor
@Observable
public final class FixtureEnvironment: AppEnvironment {
    public let session: any SessionService
    public let build: BuildInfo
    public let isSampleData = true
    public let scenario: FixtureScenario
    /// Small changes to the scenario's data (`-cmux-fixture-pins NO` and the like).
    public let options: FixtureOptions
    @ObservationIgnored private let fixtureSession: FixtureSession
    @ObservationIgnored private var cached: (id: Account.ID, scope: AccountScope)?

    public init(
        scenario: FixtureScenario = .populated, build: BuildInfo = BuildInfo(version: "1.0", build: "1", tag: "fixture"),
        options: FixtureOptions = .atLaunch()
    ) {
        self.scenario = scenario
        self.options = options
        self.build = build
        let teams = Self.launchTeams(scenario: scenario)
        let session = FixtureSession(
            state: scenario == .signedOut ? .signedOut : .signedIn(FixtureSession.account),
            teams: teams.list, teamsPhase: teams.phase,
            latency: scenario == .slow ? .seconds(2) : .milliseconds(300)
        )
        fixtureSession = session
        self.session = session
    }

    /// The sample teams, the first one (the active one) with the scenario's Macs, so its presence
    /// dots say what the Macs page lists.
    ///
    /// `-cmux-teams N` (DEBUG) keeps the first N of them, so the team drawer can be shown with one
    /// team (`1`) or none (`0`); `-cmux-teams loading` shows the teams still loading.
    private static func launchTeams(scenario: FixtureScenario) -> (list: [Team], phase: LoadPhase) {
        var teams = FixtureSession.sampleTeams
        if scenario == .empty, !teams.isEmpty { teams[0].macsOnline = [] }
        #if DEBUG
        if let wanted = UserDefaults.standard.string(forKey: "cmux-teams") {
            if wanted == "loading" { return ([], .loading) }
            if let count = Int(wanted) { teams = Array(teams.prefix(max(0, count))) }
        }
        #endif
        return (teams, .loaded)
    }

    public var scope: AccountScope? {
        guard let account = fixtureSession.state.account else {
            cached = nil
            return nil
        }
        if let cached, cached.id == account.id { return cached.scope }
        let scope = Self.makeScope(account: account, scenario: scenario, options: options)
        cached = (account.id, scope)
        return scope
    }

    private static func makeScope(account: Account, scenario: FixtureScenario, options: FixtureOptions) -> AccountScope {
        let failure = scenario == .failing
            ? UserFacingError(title: "Couldn't load", message: "Check your connection and try again.")
            : nil
        let latency: Duration = scenario == .slow ? .seconds(4) : .milliseconds(250)
        var macs = scenario == .empty ? [] : FixtureMacDirectory.sample
        if let count = options.macs { macs = Array(macs.prefix(count)) }
        var chiefRows = scenario.hasRows ? FixtureData.chiefs(scenario.rowCounts.chiefs) : []
        if !options.pins {
            for index in chiefRows.indices where chiefRows[index].isPinned { chiefRows[index].isPinned = false }
        }
        let chiefs = FixtureChiefRepository(rows: chiefRows, latency: latency, failure: failure)
        let workspaces = FixtureWorkspaceRepository(
            workspaces: scenario.hasRows && options.workspaces
                ? FixtureData.workspaces(scenario.rowCounts.workspaces, macs: macs) : [],
            macs: macs, latency: latency, failure: failure
        )
        // New Task over the sample Macs (`FixtureNewTask.swift`); a scenario with no Mac has none.
        workspaces.newTaskSource = FixtureNewTask.atLaunch(repository: workspaces, macs: macs, latency: latency)
        return AccountScope(
            account: account,
            macs: FixtureMacDirectory(
                macs: macs,
                phase: failure.map(LoadPhase.failed) ?? .loaded,
                latency: latency
            ),
            chiefs: chiefs,
            workspaces: workspaces,
            conversations: FixtureConversations(scenario: scenario)
        )
    }
}

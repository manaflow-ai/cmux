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
    @ObservationIgnored private let fixtureSession: FixtureSession
    @ObservationIgnored private var cached: (id: Account.ID, scope: AccountScope)?

    public init(scenario: FixtureScenario = .populated, build: BuildInfo = BuildInfo(version: "1.0", build: "1", tag: "fixture")) {
        self.scenario = scenario
        self.build = build
        let session = FixtureSession(
            state: scenario == .signedOut ? .signedOut : .signedIn(FixtureSession.account),
            latency: scenario == .slow ? .seconds(2) : .milliseconds(300)
        )
        fixtureSession = session
        self.session = session
    }

    public var scope: AccountScope? {
        guard let account = fixtureSession.state.account else {
            cached = nil
            return nil
        }
        if let cached, cached.id == account.id { return cached.scope }
        let scope = Self.makeScope(account: account, scenario: scenario)
        cached = (account.id, scope)
        return scope
    }

    private static func makeScope(account: Account, scenario: FixtureScenario) -> AccountScope {
        let failure = scenario == .failing
            ? UserFacingError(title: "Couldn't load", message: "Check your connection and try again.")
            : nil
        let latency: Duration = scenario == .slow ? .seconds(4) : .milliseconds(250)
        let macs = scenario == .empty ? [] : FixtureMacDirectory.sample
        let chiefs = FixtureChiefRepository(
            rows: scenario.hasRows ? FixtureData.chiefs(scenario.rowCounts.chiefs) : [],
            latency: latency, failure: failure
        )
        let workspaces = FixtureWorkspaceRepository(
            workspaces: scenario.hasRows ? FixtureData.workspaces(scenario.rowCounts.workspaces, macs: macs) : [],
            macs: macs, latency: latency, failure: failure
        )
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

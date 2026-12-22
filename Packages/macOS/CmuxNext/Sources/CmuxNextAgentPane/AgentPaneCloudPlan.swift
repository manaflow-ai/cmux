public import CmuxNextCloud
public import CmuxNextDaemon
import Foundation

/// The sizes the GitHub repos list gave (`github.repos.list`'s rows, `size_kb`), by `owner/name`.
@MainActor public final class AgentPaneGitHubRepoSizes {
    static let limit = 5_000
    private var sizes: [String: Int] = [:]

    public init() {}

    func note(_ repos: [CloudGitHubRepos.Repo]) {
        if sizes.count + repos.count > Self.limit { sizes.removeAll() }
        for repo in repos { sizes[repo.fullName.lowercased()] = repo.sizeKb }
    }

    /// The size the list gave `repository` (`owner/name`), in GitHub's KB; nil when it gave none.
    public func sizeKb(of repository: String) -> Int? { sizes[repository.lowercased()] }
}

extension AgentPaneCloudMachines {
    /// The Cloud plan before Send (`cloudMachine.list`'s `plan`): `active` with its id and the largest size it allows,
    /// `none` only when the server answered that the team has no plan, else `unknown` (not read, signed out, failed),
    /// which never gates: company and stub teams are decided by the server, never by plan names here.
    public nonisolated struct Plan: Equatable, Sendable {
        public enum State: String, Sendable { case active, noPlan = "none", unknown }
        public static let knownSizes: Set<String> = ["sm", "md", "lg", "xl", "2xl"]
        public var state: State
        public var id: String?
        public var maxSize: String?

        public static let unknown = Plan(state: .unknown)

        public init(state: State, id: String? = nil, maxSize: String? = nil) {
            (self.state, self.id, self.maxSize) = (state, id, maxSize)
        }

        /// From `cloud.plan.get`'s reply: `plan_state` (`active`, `none`, `unknown`), `plan_id` and `max_size` (`sm` to
        /// `2xl`, null). An older server sends no `plan_state`: `unknown`, which never gates.
        public init(planGet reply: JSONValue?) {
            guard let state = reply?["plan_state"]?.stringValue.flatMap(State.init(rawValue:)) else {
                self = .unknown
                return
            }
            let id = reply?["plan_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let rawMax = reply?["max_size"]?.stringValue
            let maxSize = state == .active ? rawMax.flatMap { Self.knownSizes.contains($0) ? $0 : nil } : nil
            self.init(state: state, id: state == .unknown ? nil : id, maxSize: maxSize)
        }

        /// Classic Cloud predates `plan_state`. Its paid entitlement is represented
        /// by the legacy limits in the same reply. This fallback is Classic-only.
        public init(classicPlanGet reply: JSONValue?) {
            guard let reply else { self = .unknown; return }
            if reply["plan_state"] != nil {
                self.init(planGet: reply)
                return
            }
            guard let limits = CloudMachineLimits(nextPlan: reply), limits.paysForCloud,
                  let id = limits.planId else {
                self = .unknown
                return
            }
            self.init(state: .active, id: id)
        }

        var reply: [String: Any] {
            ["state": state.rawValue, "id": id.map { $0 as Any } ?? NSNull(), "max_size": maxSize.map { $0 as Any } ?? NSNull()]
        }
    }
}

/// The last `active` plan read, for one account at a time: kept by the App-wide ``AgentPaneCloudMachines``. A `none`
/// or `unknown` (the answers that gate or could) is never kept: the next read asks the server again, so a plan bought
/// a moment ago is seen at once.
@MainActor public final class AgentPaneCloudPlanReads {
    private var kept: (account: [String?], plan: AgentPaneCloudMachines.Plan, at: ContinuousClock.Instant)?
    /// Counts ``forget()``: a read that began before one never keeps its answer after it.
    private var forgets = 0

    public init() {}

    /// The plan of `account` (its user and team), from `get` (`cloud.plan.get`); an `active` answer is reused for
    /// `age` (an open picker reads the list every few seconds). A failed read is the account's kept `active` plan past
    /// its age, else `unknown`.
    public func read(account: [String?]?, age: Duration = .seconds(60), now: ContinuousClock.Instant = .now,
                     _ get: () async throws -> JSONValue) async -> AgentPaneCloudMachines.Plan {
        guard let account else { return .unknown }
        if let kept, kept.account == account, now - kept.at < age { return kept.plan }
        let began = forgets
        guard let reply = try? await get() else { return kept(account: account) ?? .unknown }
        let plan = AgentPaneCloudMachines.Plan(planGet: reply)
        guard began == forgets else { return plan } // asked before a forget: answered, never kept
        if plan.state == .active { kept = (account, plan, now) } else { kept = nil }
        return plan
    }

    /// The kept `active` plan of `account`, with no read: nil when none is kept (not read yet, `none`, `unknown`, forgotten).
    public func kept(account: [String?]?) -> AgentPaneCloudMachines.Plan? {
        guard let account, let kept, kept.account == account else { return nil }
        return kept.plan
    }

    /// `inventory` carrying the kept `active` plan of `account` when it names none.
    public func carrying(_ inventory: AgentPaneCloudMachines.Inventory, account: [String?]?) -> AgentPaneCloudMachines.Inventory {
        guard inventory.plan == .unknown, let plan = kept(account: account) else { return inventory }
        var inventory = inventory
        inventory.plan = plan
        return inventory
    }

    /// Drops the kept read: the next ``read(account:age:now:_:)`` asks the server (a Subscribe, which may change the
    /// plan, or a page that needs the plan as it is now: `cloudMachine.list {fresh: true}`).
    public func forget() {
        kept = nil
        forgets &+= 1
    }
}

/// The pricing card's subscribable plans (`cloud.plan.subscribe`).
extension AgentPaneCloudMachines.Plan {
    public nonisolated static let offered = ["next_plus", "next_pro", "next_max"]
    public nonisolated static let subscribable = ["next_plus", "next_pro", "next_max", "pro", "max"]

    public nonisolated static func requiredDetails(_ teams: [String: Any]) -> [String: Any] {
        teams.merging(["plans": offered]) { _, plans in plans }
    }
}

public import CmuxNextCloud
public import Foundation

/// Cloud account inventory and MCP servers for Cloud v2 webviews (`cloudMachine.list` and `cloudMachine.mcpServers`).
///
/// - `cloudMachine.list {}` -> `{signedIn, loaded, machines, complete, account?, defaultSize?, team?, teams?, plan}`, read-only.
///   `cloudMachine.list {fresh: true}` (`freshList`) reads the Cloud plan again, past the kept read.
/// - `cloudMachine.mcpServers {}` -> connected MCP servers for the composer's Cloud options.
public nonisolated enum AgentPaneCloudMachineRequest: Equatable, Sendable {
    case list
    /// The list with the Cloud plan read again (`fresh: true`), not the kept read (``AgentPaneCloudPlanReads``).
    case freshList
    /// The MCP servers a Cloud chat may get, for the composer's Cloud options (``AgentPaneCloudMcpServers``).
    case mcpServers

    /// The methods, for ``AgentPageOps`` and ``AgentPaneRequest``.
    public static let methods: Set<String> = [
        "cloudMachine.list", "cloudMachine.mcpServers",
    ]
    /// Most rows one list answers.
    static let maximumListed = 200

    /// The request for `method` and `params`, nil when they break the contract.
    init?(method: String, params: [String: Any]?) {
        let params = params ?? [:]
        switch method {
        case "cloudMachine.list" where Set(params.keys) == ["fresh"]:
            guard let fresh = params["fresh"] as? Bool else { return nil }
            self = fresh ? .freshList : .list
        case "cloudMachine.list":
            guard params.isEmpty else { return nil }
            self = .list
        case "cloudMachine.mcpServers":
            guard params.isEmpty else { return nil }
            self = .mcpServers
        default:
            return nil
        }
    }

    var method: String {
        switch self {
        case .list, .freshList: "cloudMachine.list"
        case .mcpServers: "cloudMachine.mcpServers"
        }
    }
}

/// The App's side of `cloudMachine.*`: App-wide, like the account it reads. CmuxNextApp makes one,
/// sets its closures and hands it to every pane (``AgentPaneModel/cloudMachines``); a test uses its
/// own instance. Unset, every method is refused.
@MainActor
public final class AgentPaneCloudMachines {
    public static let listAge: Duration = .seconds(60)

    /// One Cloud machine row (kept empty for Cloud v2; shape preserved for callers/tests).
    public struct Machine: Equatable, Sendable {
        public var id: String
        public var name: String
        public var stage: String
        public var evictAt: Date?
        public var size: Size?
        public var cloudRegistryID: String?
        public init(id: String, name: String, stage: String, evictAt: Date? = nil, size: Size? = nil, cloudRegistryID: String? = nil) {
            (self.id, self.name, self.stage, self.evictAt, self.size) = (id, name, stage, evictAt, size)
            self.cloudRegistryID = cloudRegistryID
        }

        public struct Size: Equatable, Sendable {
            public var cpu: Int?
            public var memoryMb: Int?
            public var diskMb: Int?
            public init(cpu: Int? = nil, memoryMb: Int? = nil, diskMb: Int? = nil) {
                (self.cpu, self.memoryMb, self.diskMb) = (cpu, memoryMb, diskMb)
            }

            public init?(_ size: CloudMachine.Size?) {
                guard let size, size.cpu != nil || size.memoryMb != nil || size.storageMb != nil else { return nil }
                self.init(cpu: size.cpu, memoryMb: size.memoryMb, diskMb: size.storageMb)
            }

            var reply: [String: Any] {
                var row: [String: Any] = [:]
                for (key, value) in [("cpu", cpu), ("memoryMb", memoryMb), ("diskMb", diskMb)] {
                    if let value, value > 0 { row[key] = value }
                }
                return row
            }
        }
    }

    /// The account's Cloud state, as the App holds it now.
    public struct Inventory: Equatable, Sendable {
        public var signedIn: Bool
        public var loaded: Bool
        public var machines: [Machine]
        public var account: [String?]?
        public var complete: Bool
        public var team: Team?
        public var teams: [Team]
        public var plan: Plan
        public var lastSeenAt: Date?
        public init(signedIn: Bool, loaded: Bool, machines: [Machine], account: [String?]? = nil, complete: Bool = false,
                    team: Team? = nil, teams: [Team] = [], plan: Plan = .unknown, lastSeenAt: Date? = nil) {
            (self.account, self.complete, self.team, self.teams, self.plan, self.lastSeenAt) = (account, complete, team, teams, plan, lastSeenAt)
            (self.signedIn, self.loaded, self.machines) = (signedIn, loaded, machines)
        }
    }

    public var list: (@MainActor () async -> Inventory)?
    public var defaultMachineSize: (@MainActor () -> String?)?
    public var freshList: (@MainActor () async -> Inventory)?
    public var mcpServers: (@MainActor () async -> AgentPaneCloudMcpServers)?

    /// What follows the account's active team for ``publishTeamChange()``; a new one replaces it.
    public var teamWatch: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    /// The account's last Cloud plan read (``Plan``), reused for a minute: the list's `plan`.
    public let planReads = AgentPaneCloudPlanReads()

    public static let teamsAge: Duration = .seconds(60)

    public init() {}

    /// Maps the Cloud lifecycle vocabulary to the smaller vocabulary exposed to the webview.
    public static func paneMachine(_ machine: CloudMachine) -> Machine {
        let stage: String
        switch machine.shownStatus {
        case .running: stage = "ready"
        case .paused, .pausing: stage = "paused"
        case .provisioning: stage = "creating"
        case .starting: stage = "booting"
        case .failed, .deleting, .destroyed, .unknown: stage = "failed"
        }
        return Machine(id: machine.id, name: machine.title, stage: stage, evictAt: machine.evictAt, size: Machine.Size(machine.size))
    }

    /// Builds the account inventory from App-supplied Cloud seams while keeping lifecycle mapping in this target.
    public static func inventory(released: Bool, restore: @escaping @MainActor () async -> Void,
                                 isSignedIn: @escaping @MainActor () -> Bool, refreshTeam: @escaping @MainActor () -> Void,
                                 plan: @escaping @MainActor () async -> Plan, account: @escaping @MainActor () -> [String?],
                                 team: @escaping @MainActor () -> Team?, teams: @escaping @MainActor () -> [Team],
                                 read: @escaping @MainActor () async throws -> [CloudMachine],
                                 logError: @escaping @MainActor (any Error) -> Void) async -> Inventory {
        guard released else { return Inventory(signedIn: false, loaded: false, machines: []) }
        await restore()
        guard isSignedIn() else { return Inventory(signedIn: false, loaded: false, machines: []) }
        refreshTeam()
        let plan = await plan()
        let machines: [Machine]
        let loaded: Bool
        do { machines = try await read().map(Self.paneMachine); loaded = true }
        catch { logError(error); machines = []; loaded = false }
        return Inventory(signedIn: true, loaded: loaded, machines: machines, account: account(), complete: loaded,
                         team: team(), teams: teams(), plan: plan)
    }

    /// What each page of these machines runs on a team change: its composer reads `cloudMachine.list`
    /// again, so the Cloud row names the new team at once.
    public static let teamChangeScript = "window.dispatchEvent(new Event('cmux-cloud-team-change'))"

    private struct Page { weak var model: AgentPaneModel? }
    private var pages: [Page] = []

    /// Adds `model` to the panes a team change reaches; a closed pane's entry goes at the next add.
    func follow(_ model: AgentPaneModel) {
        pages.removeAll { $0.model == nil || $0.model === model }
        pages.append(Page(model: model))
    }

    /// Tells every pane of these machines that the account's active team changed.
    public func publishTeamChange() {
        for page in pages { page.model?.onCloudTeamChange?() }
    }
}

extension AgentPaneCloudMachineRequest {
    @MainActor
    func reply(_ machines: AgentPaneCloudMachines?, gestures: AgentPaneUserGestures) async -> [String: Any] {
        switch self {
        case .list, .freshList:
            let read = self == .freshList ? (machines?.freshList ?? machines?.list) : machines?.list
            guard let list = read else { return AgentPaneModel.unsupported(method) }
            if self == .freshList { machines?.planReads.forget() }
            let inventory = await list()
            let rows: [[String: Any]] = inventory.machines.prefix(Self.maximumListed).map { machine in
                var row: [String: Any] = ["id": machine.id, "name": machine.name, "stage": machine.stage]
                if let evictAt = machine.evictAt { row["evictAt"] = (evictAt.timeIntervalSince1970 * 1000).rounded() }
                if let size = machine.size?.reply, !size.isEmpty { row["size"] = size }
                if let id = machine.cloudRegistryID { row["cloudRegistryId"] = id }
                return row
            }
            var value: [String: Any] = ["signedIn": inventory.signedIn, "loaded": inventory.loaded, "machines": rows, "complete": inventory.complete && inventory.machines.count <= Self.maximumListed]
            if let account = inventory.account { value["account"] = account.map { $0 as Any? ?? NSNull() } }
            if let size = machines?.defaultMachineSize?() { value["defaultSize"] = size }
            if inventory.signedIn, let team = inventory.team { value["team"] = team.reply }
            if inventory.signedIn, !inventory.teams.isEmpty { value["teams"] = inventory.teams.map(\.reply) }
            value["plan"] = (inventory.signedIn ? inventory.plan : .unknown).reply
            if let lastSeenAt = inventory.lastSeenAt { value["lastSeenAt"] = (lastSeenAt.timeIntervalSince1970 * 1000).rounded(); value["complete"] = false }
            return AgentPaneReply.success(value)
        case .mcpServers:
            guard let mcpServers = machines?.mcpServers else { return AgentPaneModel.unsupported(method) }
            return AgentPaneReply.success(await mcpServers().reply)
        }
    }
}

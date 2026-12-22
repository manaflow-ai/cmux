public import CmuxNextCloud
public import Foundation

/// Cloud account inventory and MCP servers for Cloud v2 webviews (`cloudMachine.list` and `cloudMachine.mcpServers`).
///
/// - `cloudMachine.list {}` -> `{signedIn, loaded, machines, complete, account?, defaultSize?, team?, teams?, plan}`, read-only;
///   each machine `{id, name, stage, provider, size?}` (``AgentPaneCloudMachines/Provider``).
///   `cloudMachine.list {fresh: true}` (`freshList`) reads the Cloud plan again, past the kept read.
/// - `cloudMachine.mcpServers {}` -> connected MCP servers for the composer's Cloud options.
/// - `cloudMachine.resume|open|migrate {id}`: a cmux Cloud classic VM's Resume, Open terminal and Move to cmux Cloud
///   (``AgentPaneCloudMachines/classic``); a Cloud v2 machine's go to the Cloud bridge, never here. Move takes a fresh
///   gesture of the person.
public nonisolated enum AgentPaneCloudMachineRequest: Equatable, Sendable {
    case list
    /// The list with the Cloud plan read again (`fresh: true`), not the kept read (``AgentPaneCloudPlanReads``).
    case freshList
    /// The MCP servers a Cloud chat may get, for the composer's Cloud options (``AgentPaneCloudMcpServers``).
    case mcpServers
    /// A classic VM's action (``ClassicAction``) on the row `id`.
    case classic(ClassicAction, id: String)

    /// What a classic row's action asks: Resume, Open terminal or Move to cmux Cloud.
    public enum ClassicAction: String, Equatable, Sendable, CaseIterable {
        case resume, open, migrate
    }

    /// The methods, for ``AgentPageOps`` and ``AgentPaneRequest``.
    public static let methods: Set<String> = [
        "cloudMachine.list", "cloudMachine.mcpServers", "cloudMachine.migrate", "cloudMachine.open", "cloudMachine.resume",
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
        case "cloudMachine.resume", "cloudMachine.open", "cloudMachine.migrate":
            guard Set(params.keys) == ["id"], let id = params["id"] as? String, !id.isEmpty, id.count <= 200,
                  let action = ClassicAction(rawValue: String(method.dropFirst("cloudMachine.".count))) else { return nil }
            self = .classic(action, id: id)
        default:
            return nil
        }
    }

    var method: String {
        switch self {
        case .list, .freshList: "cloudMachine.list"
        case .mcpServers: "cloudMachine.mcpServers"
        case .classic(let action, _): "cloudMachine.\(action.rawValue)"
        }
    }
}

/// The App's side of `cloudMachine.*`: App-wide, like the account it reads. CmuxNextApp makes one,
/// sets its closures and hands it to every pane (``AgentPaneModel/cloudMachines``); a test uses its
/// own instance. Unset, every method is refused.
@MainActor
public final class AgentPaneCloudMachines {
    public static let listAge: Duration = .seconds(60)

    /// Where a machine of the list lives (the row's `provider`). Cloud v2 (cloud-ts: the machines the Cloud bridge
    /// starts chats on) is the one this build lists and creates; another provider (classic Cloud VMs) adds its case
    /// here, and the list, New Cloud Machine and New Cloud Workspace switch on it.
    public nonisolated enum Provider: String, Sendable, Hashable, CaseIterable {
        /// A Cloud v2 machine (`<api>/v1/cloud/v2/v1/machines`); its chats run through the Cloud bridge.
        case cloudV2 = "cloud-v2"
        /// A cmux Cloud classic VM (classic cmux.com's `/api/vm`): it hosts no Cloud chat; its row opens a terminal on
        /// it, wakes it, or moves it to cmux Cloud (``AgentPaneCloudMachines/classic``).
        case classic = "cloud-classic"

        /// The provider New Cloud Machine's `--provider` names: none, `cloud`, `cloud-v2` or `v2` is Cloud v2. Nil for
        /// a provider this build cannot create on.
        public init?(argument: String?) {
            switch argument?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case nil, "", "cloud", "cloud-v2", "v2": self = .cloudV2
            default: return nil
            }
        }

        /// A chat of this Mac's Cloud bridge can start on a machine of this provider: New Cloud Workspace's last
        /// usable machine is only ever one of these.
        public var hostsCloudChats: Bool {
            switch self {
            case .cloudV2: true
            case .classic: false
            }
        }
    }

    /// One row of the person's machine list (`cloudMachine.list` `machines`).
    public nonisolated struct Machine: Equatable, Sendable {
        public var id: String
        public var name: String
        public var stage: String
        public var evictAt: Date?
        public var size: Size?
        public var cloudRegistryID: String?
        /// Where the machine lives (the row's `provider`).
        public var provider: Provider
        /// A classic VM's move: whether this one may move to cmux Cloud now, and why not (``ClassicMoveBlock``).
        public var classicMove: ClassicMoveRow?
        public init(id: String, name: String, stage: String, evictAt: Date? = nil, size: Size? = nil, cloudRegistryID: String? = nil,
                    provider: Provider = .cloudV2, classicMove: ClassicMoveRow? = nil) {
            (self.id, self.name, self.stage, self.evictAt, self.size) = (id, name, stage, evictAt, size)
            self.cloudRegistryID = cloudRegistryID
            self.provider = provider
            self.classicMove = classicMove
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
    public nonisolated struct Inventory: Equatable, Sendable {
        public var signedIn: Bool
        public var loaded: Bool
        public var machines: [Machine]
        public var account: [String?]?
        public var complete: Bool
        public var team: Team?
        public var teams: [Team]
        public var plan: Plan
        public var lastSeenAt: Date?
        /// The account's move of its classic VMs to cmux Cloud (`classicMove`); nil hides Move everywhere.
        public var classicMove: ClassicMove?
        public init(signedIn: Bool, loaded: Bool, machines: [Machine], account: [String?]? = nil, complete: Bool = false,
                    team: Team? = nil, teams: [Team] = [], plan: Plan = .unknown, lastSeenAt: Date? = nil, classicMove: ClassicMove? = nil) {
            (self.account, self.complete, self.team, self.teams, self.plan, self.lastSeenAt) = (account, complete, team, teams, plan, lastSeenAt)
            (self.signedIn, self.loaded, self.machines, self.classicMove) = (signedIn, loaded, machines, classicMove)
        }
    }

    public var list: (@MainActor () async -> Inventory)?
    public var defaultMachineSize: (@MainActor () -> String?)?
    public var freshList: (@MainActor () async -> Inventory)?
    public var mcpServers: (@MainActor () async -> AgentPaneCloudMcpServers)?
    /// A classic VM's Resume, Open terminal or Move (the row `id`): its reply value (`{}`, Move's `{state, imported?}` or
    /// `{cancelled: true}`), or a throw the page reads as a refusal (``ClassicRefusal`` keeps its code). Unset: refused.
    public var classic: (@MainActor (AgentPaneCloudMachineRequest.ClassicAction, String) async throws -> [String: Any])?

    /// What follows the account's active team for ``publishTeamChange()``; a new one replaces it.
    public var teamWatch: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    /// The account's last Cloud plan read (``Plan``), reused for a minute: the list's `plan`.
    public let planReads = AgentPaneCloudPlanReads()

    public static let teamsAge: Duration = .seconds(60)

    public init() {}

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
                var row: [String: Any] = ["id": machine.id, "name": machine.name, "stage": machine.stage, "provider": machine.provider.rawValue]
                if let evictAt = machine.evictAt { row["evictAt"] = (evictAt.timeIntervalSince1970 * 1000).rounded() }
                if let size = machine.size?.reply, !size.isEmpty { row["size"] = size }
                if let id = machine.cloudRegistryID { row["cloudRegistryId"] = id }
                if machine.provider == .classic { row.merge(Self.classicFields(machine.classicMove)) { $1 } }
                return row
            }
            var value: [String: Any] = ["signedIn": inventory.signedIn, "loaded": inventory.loaded, "machines": rows, "complete": inventory.complete && inventory.machines.count <= Self.maximumListed]
            if let account = inventory.account { value["account"] = account.map { $0 as Any? ?? NSNull() } }
            if let size = machines?.defaultMachineSize?() { value["defaultSize"] = size }
            if inventory.signedIn, let team = inventory.team { value["team"] = team.reply }
            if inventory.signedIn, !inventory.teams.isEmpty { value["teams"] = inventory.teams.map(\.reply) }
            value["plan"] = (inventory.signedIn ? inventory.plan : .unknown).reply
            if inventory.signedIn, let move = inventory.classicMove { value["classicMove"] = move.reply }
            if let lastSeenAt = inventory.lastSeenAt { value["lastSeenAt"] = (lastSeenAt.timeIntervalSince1970 * 1000).rounded(); value["complete"] = false }
            return AgentPaneReply.success(value)
        case .mcpServers:
            guard let mcpServers = machines?.mcpServers else { return AgentPaneModel.unsupported(method) }
            return AgentPaneReply.success(await mcpServers().reply)
        case .classic(let action, let id):
            guard let classic = machines?.classic else { return AgentPaneModel.unsupported(method) }
            // A move pauses the VM and makes a machine: only on the person's own click.
            if action == .migrate, !gestures.consume() { return AgentPaneModel.transportFailure(.gestureRequired) }
            return await Self.classicReply { try await classic(action, id) }
        }
    }
}

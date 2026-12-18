public import CmuxNextAgentPane
public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation

/// The signed-in person's cmux Cloud classic VMs, through the daemon's `cloud.classic.vm` (cmux-cloud-api
/// `classic.rs`: classic cmux.com's `/api/vm` with the Stack session classic and cmux NEXT share). Rust sends and reads
/// each route; this type only forwards.
public nonisolated struct CloudClassicVMs: Sendable {
    /// One `classic.vm` call: its args in, its answer body out (``CloudDaemon/daemon(_:_:timeout:auth:tail:)``).
    public typealias Call = @Sendable (_ args: [String: any Sendable], _ timeout: Duration) async throws -> Data

    /// One classic VM as the list answers it: classic's status word and the composer's stage for it.
    public struct VM: Decodable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var status: String
        public var stage: String
        public init(id: String, name: String, status: String, stage: String) {
            (self.id, self.name, self.status, self.stage) = (id, name, status, stage)
        }
    }

    /// A route to a classic VM's daemon this build can dial (trusted carrier: no token).
    public struct Attach: Decodable, Equatable, Sendable {
        public var route: String
        public var session: String
        public init(route: String, session: String) { (self.route, self.session) = (route, session) }
    }

    private let call: Call

    public init(call: @escaping Call) { self.call = call }

    public func list() async throws -> [VM] {
        struct Reply: Decodable { var machines: [VM] }
        return try JSONDecoder().decode(Reply.self, from: await call(["verb": "list"], .seconds(25))).machines
    }

    public func resume(_ id: String) async throws {
        _ = try await call(["verb": "resume", "id": id], .seconds(70))
    }

    public func attach(_ id: String, deviceFingerprint: String) async throws -> Attach {
        try JSONDecoder().decode(Attach.self, from: await call(["verb": "attach", "id": id, "device_fingerprint": deviceFingerprint], .seconds(30)))
    }

    /// This Mac's tunnel into the account's private classic network: the wg-quick config, `PrivateKey` blank.
    public func enroll(publicKey: String, deviceID: String, deviceFingerprint: String, deviceName: String) async throws -> String {
        struct Reply: Decodable { var clientConfig: String }
        let args: [String: any Sendable] = ["verb": "enroll", "client_public_key": publicKey, "device_id": deviceID,
                                            "device_fingerprint": deviceFingerprint, "tunnel_purpose": "cmux-next-terminal",
                                            "device_name": deviceName]
        return try JSONDecoder().decode(Reply.self, from: await call(args, .seconds(30))).clientConfig
    }
}

extension CloudClassicVMs {
    /// The person's classic VMs as the signed-in person of `auth`, for the active team.
    public init(auth: CloudAuth, configuration: CloudConfiguration) {
        let daemon = CloudDaemon.classic(configuration: configuration, tokens: { try await auth.tokens() },
                                         teamID: { await auth.teamID }, machineIO: auth.machineIO)
        self.init { args, timeout in try await daemon.daemon("classic.vm", args, timeout: timeout + .seconds(10), auth: "stack") }
    }
}

/// The platform's word on moving classic VMs to cmux Cloud (`cloud.migration.status`): the account's state, the new
/// machines' ids, and each classic VM's own (`vms`: `{id | classicVmId, eligible, reason?, state?}`; only a paid plan
/// moves, `reason: plan.required`). Read leniently: a field it lacks is left out.
public nonisolated struct CloudClassicMigrationStatus: Equatable, Sendable {
    public var state: String
    public var count: Int
    public var imported: [String]
    /// Each classic VM the platform named, by its classic id.
    public var vms: [String: AgentPaneCloudMachines.ClassicMoveRow]
    /// The classic VMs already moved: never listed again.
    public var moved: Set<String>

    public init(state: String, count: Int = 0, imported: [String] = [], vms: [String: AgentPaneCloudMachines.ClassicMoveRow] = [:],
                moved: Set<String> = []) {
        (self.state, self.count, self.imported, self.vms, self.moved) = (state, count, imported, vms, moved)
    }

    /// The status `answer` says, nil for an answer with no state.
    public init?(_ answer: JSONValue) {
        guard let state = answer["state"]?.stringValue, !state.isEmpty else { return nil }
        self.init(state: state, count: Int(answer["classic_count"]?.doubleValue ?? answer["classicCount"]?.doubleValue ?? 0),
                  imported: (answer["imported"]?.arrayValue ?? []).compactMap(\.stringValue))
        for vm in answer["vms"]?.arrayValue ?? answer["machines"]?.arrayValue ?? [] {
            guard let id = (vm["classicVmId"] ?? vm["classic_vm_id"] ?? vm["id"])?.stringValue, !id.isEmpty else { continue }
            if vm["state"]?.stringValue == "moved" || vm["moved"]?.boolValue == true { moved.insert(id); continue }
            if let eligible = vm["eligible"]?.boolValue {
                vms[id] = .init(eligible: eligible, reason: vm["reason"]?.stringValue)
            }
        }
    }

    /// The machine list's classic rows and the account's `classicMove`: a moved VM is left out (all of them when the
    /// account's move is done and the platform names none), each row carries its own move word, and the account's
    /// move shows while a classic row is left (or while it runs, or once it is done).
    public static func inventory(_ vms: [CloudClassicVMs.VM], status: Self?) -> (machines: [AgentPaneCloudMachines.Machine],
                                                                                 move: AgentPaneCloudMachines.ClassicMove?) {
        let allMoved = status?.state == "moved" && status?.vms.isEmpty == true && status?.moved.isEmpty == true
        let listed = allMoved ? [] : vms.filter { status?.moved.contains($0.id) != true }
        let machines = listed.map {
            AgentPaneCloudMachines.Machine(id: $0.id, name: $0.name, stage: $0.stage, provider: .classic, classicMove: status?.vms[$0.id])
        }
        guard let status, let state = AgentPaneCloudMachines.ClassicMove.State(rawValue: status.state),
              state != .available || !machines.isEmpty else { return (machines, nil) }
        return (machines, .init(state: state, count: machines.count, imported: status.imported))
    }
}

/// A cmux Cloud classic VM's actions from the composer (`cloudMachine.resume|open|migrate`): Resume wakes it on
/// classic; Move asks the person (the sheet says what moves and what does not), then starts the platform's move.
@MainActor
public struct CloudClassicActions {
    public var vms: () -> CloudClassicVMs
    /// A Cloud app op (`cloud.migration.start`, `cloud.migration.status`) as the person.
    public var op: CloudAppOp
    /// The person's yes to the move (title, body, button).
    public var confirm: (String, String, String) async -> Bool
    /// A terminal workspace on the VM; throws ``AgentPaneCloudMachines/ClassicRefusal`` when it cannot open.
    public var open: (String) async throws -> Void

    public init(vms: @escaping () -> CloudClassicVMs, op: @escaping CloudAppOp, confirm: @escaping (String, String, String) async -> Bool,
                open: @escaping (String) async throws -> Void) {
        (self.vms, self.op, self.confirm, self.open) = (vms, op, confirm, open)
    }

    /// The platform's move status, nil when it has none for this account (an unknown or disabled op).
    public func status() async -> CloudClassicMigrationStatus? {
        (try? await op("cloud.migration.status", .object([:]), nil, .script)).flatMap(CloudClassicMigrationStatus.init)
    }

    /// The reply of `action` on the classic VM `id`.
    public func run(_ action: AgentPaneCloudMachineRequest.ClassicAction, _ id: String) async throws -> [String: Any] {
        switch action {
        case .resume:
            do { try await vms().resume(id) } catch { throw Self.refusal(error) }
            return [:]
        case .open:
            try await open(id)
            return [:]
        case .migrate:
            guard await confirm(CloudClassicStrings.moveTitle, CloudClassicStrings.moveBody, CloudClassicStrings.moveButton) else {
                return ["cancelled": true]
            }
            let started: JSONValue
            do { started = try await op("cloud.migration.start", .object(["classicVmId": .string(id)]), UUID().uuidString, .user) } catch {
                throw Self.refusal(error)
            }
            let after = await status()
            let moved = after?.state == "moved" || after?.moved.contains(id) == true
            var reply: [String: Any] = ["state": moved ? "moved" : (started["state"]?.stringValue ?? "moving")]
            if let imported = after?.imported, !imported.isEmpty { reply["imported"] = imported }
            return reply
        }
    }

    /// A refusal the page reads by its code: a paid plan's, an older classic daemon's, or classic's own words.
    nonisolated static func refusal(_ error: any Error) -> AgentPaneCloudMachines.ClassicRefusal {
        if let failure = error as? CloudAppOpFailure {
            if failure.code == CloudAppOpFailure.planRequired || failure.code.hasSuffix("plan.required") {
                return .init(code: "cloud.plan.required", message: CloudClassicStrings.needsPaidPlan)
            }
            return .init(code: failure.code, message: failure.description)
        }
        if let api = error as? CloudAPIError {
            switch api {
            case .planRequired: return .init(code: "cloud.plan.required", message: CloudClassicStrings.needsPaidPlan)
            case .http(let status, let code, let message, _, _):
                if status == 403, code?.hasSuffix("plan.required") == true || code?.hasSuffix("plan_required") == true {
                    return .init(code: "cloud.plan.required", message: CloudClassicStrings.needsPaidPlan)
                }
                if code == CloudClassicStrings.daemonIncompatibleCode { return .init(code: code!, message: CloudClassicStrings.olderCmux) }
                return .init(code: code ?? "cloud.classic.failed", message: message ?? api.localizedDescription)
            default: break
            }
        }
        return .init(code: "cloud.classic.failed", message: error.localizedDescription)
    }
}

/// The classic VM actions' words.
nonisolated enum CloudClassicStrings {
    static let daemonIncompatibleCode = "cloud.classic.daemon_incompatible"
    static var moveTitle: String {
        String(localized: "cloud.classic.move.title", defaultValue: "Move to cmux Cloud?", table: "Cloud", bundle: .localizedModule)
    }
    static var moveBody: String {
        String(localized: "cloud.classic.move.body",
               defaultValue: "The classic machine is paused, and a snapshot of it becomes a new cmux Cloud machine. Published URLs, custom domains and API keys don’t move. The classic machine is kept.",
               table: "Cloud", bundle: .localizedModule)
    }
    static var moveButton: String {
        String(localized: "cloud.classic.move.button", defaultValue: "Move", table: "Cloud", bundle: .localizedModule)
    }
    static var needsPaidPlan: String {
        String(localized: "cloud.classic.needsPaidPlan", defaultValue: "Moving a classic machine needs a paid plan.", table: "Cloud", bundle: .localizedModule)
    }
    static var olderCmux: String {
        String(localized: "cloud.classic.olderCmux", defaultValue: "This classic machine runs an older cmux. Move it to cmux Cloud to use it here.",
               table: "Cloud", bundle: .localizedModule)
    }
}

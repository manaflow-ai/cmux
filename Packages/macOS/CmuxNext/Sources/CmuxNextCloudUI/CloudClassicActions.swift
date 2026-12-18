public import CmuxNextAgentPane
public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation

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
                if let code, code == CloudClassicStrings.daemonIncompatibleCode {
                    return .init(code: code, message: CloudClassicStrings.olderCmux)
                }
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

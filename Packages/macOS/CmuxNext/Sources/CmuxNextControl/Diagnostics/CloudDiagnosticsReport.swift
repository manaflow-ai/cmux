public import CmuxNextDaemon
public import CmuxNextCloud
public import CmuxNextSettings
import Foundation

/// The JSON that Cloud Diagnostics' Copy details copies (and a CLI or MCP run
/// of `cloudDiagnostics` returns as `details`): the account, and a row per
/// Cloud machine. No secrets.
public struct CloudDiagnosticsReport {
    public init() {}
    /// The control socket's JSON (CmuxNextDaemon has its own of the same name).
    public typealias JSONValue = CmuxNextSettings.JSONValue

    /// The account half. `teamName` is the team's display name from the
    /// account's team list, which the app already holds (no request), nil when
    /// the list lacks it; `teamID` stays the UUID.
    public struct Account: Sendable, Equatable {
        public var backend: String
        public var backendKind: String
        public var signedIn: Bool
        public var email: String?
        public var teamID: String?
        public var teamName: String?
        public var unavailable: String?
        public var lastError: String?

        public init(backend: String, backendKind: String, signedIn: Bool, email: String?, teamID: String?, teamName: String?,
                    unavailable: String? = nil, lastError: String? = nil) {
            self.backend = backend
            self.backendKind = backendKind
            self.signedIn = signedIn
            self.email = email
            self.teamID = teamID
            self.teamName = teamName.flatMap { $0.isEmpty ? nil : $0 }
            self.unavailable = unavailable
            self.lastError = lastError
        }
    }

    /// The copied details: the account and every Cloud machine's row, as pretty JSON.
    public static func details(_ account: Account, machines rows: [JSONValue]) -> String {
        let report: JSONValue = .object([
            "backend": .string(account.backend),
            "backend_kind": .string(account.backendKind),
            "signed_in": .bool(account.signedIn),
            "email": jsonText(account.email),
            "team_id": jsonText(account.teamID),
            "team_name": jsonText(account.teamName),
            "unavailable": jsonText(account.unavailable),
            "last_error": jsonText(account.lastError),
            "machines": .array(rows),
        ])
        return (try? DeterministicJSON().string(report.foundationObject, pretty: true)) ?? ""
    }

    /// Who the all-well line names: the email, else the team's name, and the
    /// team's UUID only when the team list has no name for it.
    public static func accountLabel(_ account: Account) -> String {
        account.email ?? account.teamName ?? account.teamID ?? ""
    }

    /// Sanitized machine rows for the copied report and the CLI diagnostics result.
    public static func machineRows(_ machines: [CloudMachine]) -> [JSONValue] {
        machines.map { machine in
            .object(["id": .string(machine.id), "title": .string(machine.title),
                     "status": .string(machine.shownStatus.rawValue), "provider": .string(machine.provider)])
        }
    }

    /// The small machine facts set used to choose the human diagnostics summary.
    public static func machineSummary(_ machines: [CloudMachine]) -> [[String: String]] {
        machines.map { ["id": $0.id, "title": $0.title, "status": $0.shownStatus.rawValue] }
    }

    /// Every field of `identify`, under its wire name.
    public static func identityFields(_ identity: DaemonIdentity) -> [String: JSONValue] {
        let names = { (list: [String]) in JSONValue.array(list.map(JSONValue.string)) }
        return [
            "app": .string(identity.app),
            "version": .string(identity.version),
            "build_commit": jsonText(identity.buildCommit),
            "build_id": jsonText(identity.buildID),
            "ghostty_commit": jsonText(identity.ghosttyCommit),
            "protocol": .number(Double(identity.protocolVersion)),
            "capabilities": names(identity.capabilities),
            "session": .string(identity.session),
            "pid": .number(Double(identity.pid)),
            "registry_id": jsonText(identity.registryID),
            "machine_id": jsonText(identity.machineResourceID?.rawValue),
            "session_resource_id": jsonText(identity.sessionResourceID?.rawValue),
            "machine_platform": identity.machinePlatform.map { JSONValue.object(["os": jsonText($0.os), "arch": jsonText($0.arch)]) } ?? .null,
            "machine_capabilities": names(identity.machineCapabilities),
            "machine_name": jsonText(identity.machineName),
            "generation": .string(identity.generation.rawValue),
            "workspace_revision": .number(Double(identity.workspaceRevision)),
            "lifecycle_ready": .bool(identity.lifecycleReady),
            "launch_snapshot_path": jsonText(identity.launchSnapshotPath),
            "cli_path": jsonText(identity.cliPath),
        ]
    }

    private static func jsonText(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
}

public import CmuxNextActions
public import CmuxNextCloud
public import CmuxNextDaemonService
import Foundation

/// The stable action result shape shared by `cmux cloud list-machines` and VM shortcuts.
public struct CloudMachineListReply {
    public init() {}
    public static func diagnosticsSummary(unavailable: String?, signedIn: Bool, accountLabel: String, machines: [CloudMachine]) -> String {
        let facts: [String: Any] = ["unavailable": unavailable as Any, "signedIn": signedIn,
                                    "accountLabel": accountLabel, "machines": machines.map { ["id": $0.id, "title": $0.title, "status": $0.shownStatus.rawValue] }]
        let summary = CloudHandlerRules().ask("cloud_handler_diagnostics", facts.compacted)?["summary"]
        return CloudHandlerRules.text(CloudHandlerRules.decodeSaid(summary ?? NSNull()))
    }

    public static func bind(into registry: ActionRegistry, unavailable: @escaping @MainActor () -> String?, read: @escaping @MainActor () async -> [String: ActionResultValue]) {
        registry.bind("cloudListMachines", unavailable: unavailable) { [weak registry] _ in
            let task: ActionResultWork = Task { .success(await read()) }
            registry?.track(result: task)
        }
    }

    public static func read(signedIn: Bool, appOp: @escaping CloudAppOp, userID: String?, teamID: String?, errorText: @escaping (any Error) -> String) async -> [String: ActionResultValue] {
        guard signedIn else { return fields(signedIn: false, loaded: false, machines: [], userID: nil, teamID: nil, lastError: nil) }
        do {
            let machines = try await CloudMachineListReader(appOp: appOp).read()
            return fields(signedIn: true, loaded: true, machines: machines, userID: userID, teamID: teamID, lastError: nil)
        } catch {
            return fields(signedIn: true, loaded: false, machines: [], userID: userID, teamID: teamID, lastError: errorText(error))
        }
    }

    public static func readRecords(signedIn: Bool, available: Bool, appOp: @escaping CloudAppOp, errorText: @escaping (any Error) -> String) async -> (machines: [CloudMachine], lastError: String?) {
        guard signedIn, available else { return ([], nil) }
        var machines: [CloudMachine] = []
        var lastError: String?
        do { machines = try await CloudMachineListReader(appOp: appOp).read() } catch { lastError = errorText(error) }
        return (machines, lastError)
    }

    public static func fields(signedIn: Bool, loaded: Bool, machines: [CloudMachine], userID: String?, teamID: String?, lastError: String?) -> [String: ActionResultValue] {
        var fields: [String: ActionResultValue] = [
            "loaded": .bool(loaded),
            "count": .int(loaded ? machines.count : 0),
            "machines": .array(loaded ? machines.map(row) : []),
            "creating": .array([]),
            "account": .object([
                "signed_in": .bool(signedIn),
                "user_id": userID.map(ActionResultValue.string) ?? .null,
                "team_id": teamID.map(ActionResultValue.string) ?? .null,
            ]),
        ]
        if let lastError { fields["last_error"] = .string(lastError) }
        return fields
    }

    private static func row(_ machine: CloudMachine) -> ActionResultValue {
        var row: [String: ActionResultValue] = [
            "machine_id": .string(machine.id),
            "target": .string("machine:\(machine.id)"),
            "title": .string(machine.title),
            "status": .string(machine.shownStatus.rawValue),
            "linked": .bool(false),
            "created_by": machine.createdBy.map(ActionResultValue.string) ?? .null,
        ]
        if let createdAt = machine.createdAt { row["created_at"] = .string(createdAt.formatted(.iso8601)) }
        if let runningSince = machine.runningSince {
            row["running_since_ms"] = .double((runningSince.timeIntervalSince1970 * 1_000).rounded())
            row["provider_running_since"] = .double(runningSince.timeIntervalSince1970)
        }
        if let disk = machine.size?.storageMb { row["disk_allocated_mb"] = .int(disk) }
        if let failure = machine.lastChangeFailure {
            row["error"] = .object(["code": .string(failure.code), "message": .string(failure.message)])
        }
        if let failure = machine.pendingError {
            row["pending_error"] = .object(["code": .string(failure.code), "message": .string(failure.text)])
        }
        return .object(row)
    }
}

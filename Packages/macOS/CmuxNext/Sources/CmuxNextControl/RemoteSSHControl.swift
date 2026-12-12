public import CmuxNextSettings
import Foundation

/// Parsed parameters for the `remote.ssh` control socket RPC (`cmux ssh [user@]host` inside cmux NEXT).
public struct RemoteSSHParams: Sendable, Equatable {
    public let destination: String
    public let session: String?
    public let binary: String?
    public let stateDir: String?
    public let name: String?
    public let focus: Bool
    public let newWorkspace: Bool

    public static func parse(_ params: [String: JSONValue]) throws -> RemoteSSHParams {
        guard let destination = params["destination"]?.stringValue,
              !destination.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ControlError.invalidParams("destination is required")
        }
        return RemoteSSHParams(
            destination: destination,
            session: params["session"]?.stringValue,
            binary: params["binary"]?.stringValue,
            stateDir: params["state_dir"]?.stringValue,
            name: params["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
            focus: params["focus"]?.boolValue ?? true,
            newWorkspace: params["new_workspace"]?.boolValue ?? true
        )
    }

    /// Formats one SSH machine row for `remote.machines`.
    public static func machineRow(
        id: String, name: String, destination: String, session: String, remoteBinary: String,
        status: String, link: String, detail: String?, autoConnect: Bool, sessionID: String?,
        daemonVersion: String?, compatibility: String?, missingFeatures: [String],
        workspaces: [(id: String, ref: String, name: String)]
    ) -> JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "destination": .string(destination),
            "session": .string(session),
            "remote_binary": .string(remoteBinary),
            "status": .string(status),
            "link": .string(link),
            "detail": detail.map(JSONValue.string) ?? .null,
            "connect_at_launch": .bool(autoConnect),
            "session_id": sessionID.map(JSONValue.string) ?? .null,
            "daemon_version": daemonVersion.map(JSONValue.string) ?? .null,
            "compatibility": compatibility.map(JSONValue.string) ?? .null,
            "missing_features": .array(missingFeatures.map(JSONValue.string)),
            "workspaces": .array(workspaces.map { .object(["id": .string($0.id), "ref": .string($0.ref), "name": .string($0.name)]) }),
        ])
    }

    /// Formats the `remote.ssh` reply object.
    public static func reply(machineID: String, name: String, destination: String, status: String) -> JSONValue {
        .object([
            "machine_id": .string(machineID),
            "name": .string(name),
            "destination": .string(destination),
            "status": .string(status),
        ])
    }
}

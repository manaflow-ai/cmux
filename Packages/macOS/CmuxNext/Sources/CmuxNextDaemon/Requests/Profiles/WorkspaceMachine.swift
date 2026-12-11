import Foundation

// The cmux Cloud machine that owns a workspace (`personal-workspace-machine-v1`), kept in the home
// session's personal state: which machine a workspace booted, from which environment, and where
// that machine is in its life. The app runs each life step on the machine and records it with
// `set-workspace-machine`; the daemon refuses an illegal step. `SetWorkspaceMachineRequest` and
// `WorkspaceMachineStep` are generated from the SDK schema (swift_app/bindings.json).

/// Where a workspace's machine is in its life.
public enum WorkspaceMachineState: String, Sendable, Hashable, Codable {
    case starting
    case running
    case paused
    case deleted
}

/// One workspace's machine (`list-personal.workspace_machines`, `set-workspace-machine`).
public struct WorkspaceMachineRecord: Sendable, Hashable, Codable {
    public var workspaceKey: String
    public var machine: String
    public var environment: String
    public var state: WorkspaceMachineState
    /// The machine's daemon session once it ran; nil before.
    public var sessionID: String?

    public init(workspaceKey: String, machine: String, environment: String, state: WorkspaceMachineState,
                sessionID: String? = nil) {
        self.workspaceKey = workspaceKey
        self.machine = machine
        self.environment = environment
        self.state = state
        self.sessionID = sessionID
    }

    enum CodingKeys: String, CodingKey {
        case machine, environment, state
        case workspaceKey = "workspace_key"
        case sessionID = "session_id"
    }
}

/// `set-workspace-machine`'s answer: the machine after the step (state `deleted` once removed).
public struct WorkspaceMachineResult: Decodable, Sendable, Equatable {
    public var workspaceMachine: WorkspaceMachineRecord

    enum CodingKeys: String, CodingKey {
        case workspaceMachine = "workspace_machine"
    }
}

extension DaemonConnection {
    /// Whether this daemon keeps the machine of each workspace.
    public var supportsWorkspaceMachines: Bool {
        identity?.supports(DaemonCapability.personalWorkspaceMachine.rawValue) == true
    }

    /// Runs one life step of the machine that owns `key`; `claim` needs `machine` and `environment`,
    /// `running` needs `sessionID`. Throws `missingCapabilities` on a daemon without it.
    @discardableResult
    public func setWorkspaceMachine(_ key: String, step: WorkspaceMachineStep, machine: String? = nil,
                                    environment: String? = nil,
                                    sessionID: String? = nil) async throws -> WorkspaceMachineRecord {
        let request = SetWorkspaceMachineRequest(workspaceKey: key, step: step, machine: machine,
                                                 environment: environment, sessionID: sessionID)
        let result = try await self.request(request)
        return result.workspaceMachine
    }
}

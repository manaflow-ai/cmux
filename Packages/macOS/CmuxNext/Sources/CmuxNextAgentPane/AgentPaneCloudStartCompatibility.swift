import CmuxNextCloud
import Foundation

/// The Cloud start facts retained by the app while a new chat is being placed.
/// The current Cloud terminal flow resolves the machine in the app layer, so this
/// value keeps only the state needed by the recents and repick paths.
public nonisolated struct AgentPaneCloudStart: Sendable, Equatable {
    public var task: String
    public var home: Bool
    public var machine: String?
    public var usesMachineLogin: Bool
    /// The Cloud options' requested machine size, when the composer supplied one.
    public var requestedSize: CloudChatSize?
    /// The largest size allowed by the selected account plan, when known.
    public var planMax: CloudChatSize?
    /// The preflight folder byte count used by the size refusal card.
    public var folderBytes: Int64?

    public init(task: String = "", home: Bool = false, machine: String? = nil, usesMachineLogin: Bool = false,
                requestedSize: CloudChatSize? = nil, planMax: CloudChatSize? = nil, folderBytes: Int64? = nil) {
        self.task = task
        self.home = home
        self.machine = machine
        self.usesMachineLogin = usesMachineLogin
        self.requestedSize = requestedSize
        self.planMax = planMax
        self.folderBytes = folderBytes
    }
}

/// A repick request identifying the Cloud machine that should receive a pending start.
public nonisolated struct AgentPaneCloudRepick: Sendable, Equatable {
    public var machine: String?
    public var name: String?

    public init(machine: String? = nil, name: String? = nil) {
        self.machine = machine
        self.name = name
    }
}

/// Version marker for the wake-on-intent hint sent by the app to the Cloud rules.
public struct AgentPaneCloudWakeOnIntent {
    public init() {}
    public static let version = 1
}

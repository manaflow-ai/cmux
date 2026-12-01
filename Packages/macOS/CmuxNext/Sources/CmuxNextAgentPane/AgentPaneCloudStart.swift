import CmuxNextCompat
public import CmuxNextSettings
public import Foundation

/// Retired Cloud chat start envelope (Cloud VMs removed from cmux-next).
public nonisolated struct AgentPaneCloudStart: Sendable, Equatable {
    public var task: String
    public var attachments: [JSONValue] = []
    public var cwd: String?
    public var home = false
    public var repository: String?
    public var harness: String?
    public var model: String?
    public var mode: String?
    public var effort: String?
    public var account: String?
    public var environment: String?
    public var machine: String?
    public var usesMachineLogin = false
    public var reservationKey: String?
    public var folderBytes: Int64?
    public var team: String?
    public var replacesChat: String?
    public var key: String
    public var uploadRoot: String?
    public var carriedFiles: Set<String> = []
    public var stagedFiles: Set<String> = []

    public init(task: String, cwd: String?, harness: String? = nil, model: String? = nil, key: String, environment: String? = nil, reservationKey: String? = nil) {
        (self.task, self.cwd, self.harness, self.model, self.key) = (task, cwd, harness, model, key)
        self.environment = environment
        self.reservationKey = reservationKey
    }

    public init?(params: [String: Any]?) { nil }

    @MainActor public static func waking(_ on: Bool, start key: String, to view: AgentPaneView) {}

    public static func uploadRoot(of folder: String) -> String { folder }

    public static func gitFolders(of root: String) -> [String] { [] }
}

public nonisolated struct AgentPaneCloudRepick: Sendable, Equatable {
    public var machine: String?
    public var name: String?
    public init?(params: [String: Any]?) { nil }
}

@MainActor
struct AgentPaneHandOff {
    let model: AgentPaneModel

    func sandbox(task: String, agent: String?, key: String) async -> [String: Any] {
        AgentPaneModel.unsupported("sandbox.run")
    }

    func cloud(_ start: AgentPaneCloudStart) async -> [String: Any] {
        AgentPaneModel.unsupported("cloud.startChat")
    }
}

extension AgentPaneModel {
    func startCloudChat(_ start: AgentPaneCloudStart) async -> [String: Any] {
        Self.unsupported("cloud.startChat")
    }

    func repickCloudChat(_ repick: AgentPaneCloudRepick) async -> [String: Any] {
        Self.unsupported("cloud.repickChat")
    }

    func answerCloudStart(_ answer: AgentPaneCloudAnswer) async -> [String: Any] {
        Self.unsupported("cloud.answerStart")
    }

    func signInToCloud(key: String) async -> [String: Any] {
        Self.unsupported("cloud.signIn")
    }

    func signInForCloud(key: String) async -> [String: Any] {
        Self.unsupported("cloud.signIn")
    }

    func setUpCloud(key: String?, action: String, family: String, machine: String?, environment: String? = nil) async -> [String: Any] {
        Self.unsupported("cloud.setUp")
    }

    func connectCloud(family: String, machine: String?, environment: String? = nil) async -> [String: Any] {
        Self.unsupported("cloud.connect")
    }

    func cloudSetupState(machine: String?, environment: String? = nil) async -> [String: Any] {
        Self.unsupported("cloud.setup.state")
    }

    func cloudPickerSetupState() async -> [String: Any] {
        AgentPaneReply.success([:])
    }

    func cancelCloudSignIn(expired: Bool) -> [String: Any] {
        cloudSignInGeneration += 1
        if expired {
            cloudSignInBrowser?.cancel()
            cloudSignInBrowser = nil
        }
        return AgentPaneReply.success()
    }
}

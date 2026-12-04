import Foundation

/// One Settings gesture on Cloud environments (`cmux.settings.environments.run`).
public nonisolated struct CloudEnvironmentsRun: Codable, Equatable, Sendable {
    /// Refresh the list; Save (create, or edit with ``id``); Build; Delete.
    public enum Action: String, Codable, Sendable { case refresh, save, build, delete }
    public var action: Action
    public var id: String?
    public var name: String?
    public var repo: String?
    public var setupScript: String?
    /// The whole variable list on a Save; nil leaves it as it is.
    public var env: [CloudEnvironmentVariable]?
    /// Secrets a Save writes after `cloud.environment.set`, never inside it (their values stay out of the op).
    public var secrets: [CloudEnvironmentSecretWrite]?

    private enum CodingKeys: String, CodingKey {
        case action, id, name, repo, env, secrets
        case setupScript = "setup_script"
    }

    public init(action: Action, id: String? = nil, name: String? = nil, repo: String? = nil, setupScript: String? = nil,
                env: [CloudEnvironmentVariable]? = nil, secrets: [CloudEnvironmentSecretWrite]? = nil) {
        self.action = action
        self.id = id
        self.name = name
        self.repo = repo
        self.setupScript = setupScript
        self.env = env
        self.secrets = secrets
    }
}

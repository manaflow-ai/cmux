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

/// A new environment as the composer's store creates it (`POST /v1/cloud-environments`, the daemon's
/// `cloud-environment create`): Settings' Add writes there, where the composer and `cmux env create` make theirs, so its
/// secrets can name their hosts. Secrets are written after it (``CloudEnvironmentSecretWrite``), never in it.
public nonisolated struct CloudEnvironmentNew: Encodable, Equatable, Sendable {
    public nonisolated struct Variable: Encodable, Equatable, Sendable {
        public var name: String
        public var value: String
    }

    public var name: String
    /// `owner/name`; nil for none.
    public var repo: String?
    /// The branch a `owner/name@branch` names; nil for the default branch.
    public var ref: String?
    public var setupScript: String
    public var envVars: [Variable]

    private enum CodingKeys: String, CodingKey {
        case name, repo, ref
        case setupScript = "setup_script"
        case envVars = "env_vars"
    }

    /// The fields of an Add's Save: its plain variables (a secret's name and value go in ``CloudEnvironmentsRun/secrets``).
    public init(_ request: CloudEnvironmentsRun) {
        name = request.name ?? ""
        let repo = (request.repo ?? "").trimmingCharacters(in: .whitespaces)
        let parts = repo.split(separator: "@", maxSplits: 1).map(String.init)
        self.repo = parts.first.flatMap { $0.isEmpty ? nil : $0 }
        ref = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        setupScript = request.setupScript ?? ""
        envVars = (request.env ?? []).compactMap { variable in variable.value.map { Variable(name: variable.name, value: $0) } }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(repo, forKey: .repo)
        try c.encodeIfPresent(ref, forKey: .ref)
        try c.encode(setupScript, forKey: .setupScript)
        try c.encode(envVars, forKey: .envVars)
    }
}

/// The composer's environment store (`/v1/cloud-environments`) as Settings writes it: Add creates there, and a
/// secret's value and hosts go there after any Save.
public struct CloudEnvironmentEditorStore {
    /// Creates ENVIRONMENT; its id.
    public typealias Create = @MainActor (_ environment: CloudEnvironmentNew) async throws -> String
    /// `set_secrets` on environment `id`.
    public typealias WriteSecrets = @MainActor (_ id: String, _ secrets: [CloudEnvironmentSecretWrite]) async throws -> Void

    public let create: Create
    public let writeSecrets: WriteSecrets

    public init(create: @escaping Create, writeSecrets: @escaping WriteSecrets) {
        self.create = create
        self.writeSecrets = writeSecrets
    }
}

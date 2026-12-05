public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation

/// Settings' Cloud Environments card on the composer's store (`/v1/cloud-environments`), through the daemon requests the
/// composer's Environment editor sends: Add is `cloud-environment create`, and each secret's value and hosts
/// `cloud-environment update` (`set_secrets`), never `cloud.environment.set`.
public struct CloudEnvironmentSecretWriter {
    public init() {}
    /// Why the write could not start: no daemon connection or no platform address yet.
    public struct Unavailable: LocalizedError {
        public var errorDescription: String? { "Cloud isn't connected yet." }
    }

    /// The composer's store as the card writes it: CONNECTION read when it runs; the bearer a fresh access token for the
    /// signed-in person's team (`cmux auth token`'s), the platform the configuration's.
    @MainActor public static func store(connection: @escaping @MainActor () -> DaemonConnection?, auth: CloudAuth,
                                        identity: MacInstallIdentity) -> CloudEnvironmentEditorStore {
        let send: @MainActor (String, CmuxNextDaemon.JSONValue) async throws -> CmuxNextDaemon.JSONValue = { [weak auth] action, params in
            guard let auth, let connection = connection(), let platform = auth.configuration.artifactsAPIBaseURL() else { throw Unavailable() }
            let token = try await identity.accessToken(team: try auth.accessTokenTeam(requested: nil)).accessToken
            return try await connection.request(CloudEnvironmentRequest(action: action, params: params, platformOrigin: platform.absoluteString,
                                                                        accessToken: token),
                                                timeout: .seconds(30))
        }
        return CloudEnvironmentEditorStore(
            create: { environment in
                let answer = try await send("create", try await createParams(environment))
                guard let id = answer["id"]?.stringValue else { throw Unavailable() }
                return id
            },
            writeSecrets: { id, secrets in _ = try await send("update", try await params(id: id, secrets: secrets)) })
    }

    /// `cloud-environment create`'s params for ENVIRONMENT, built off the main actor.
    @concurrent nonisolated static func createParams(_ environment: CloudEnvironmentNew) async throws -> CmuxNextDaemon.JSONValue {
        .object(["environment": try JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: JSONEncoder().encode(environment))])
    }

    /// `cloud-environment update`'s params writing SECRETS on environment ID, built off the main actor.
    @concurrent nonisolated static func params(id: String, secrets: [CloudEnvironmentSecretWrite]) async throws -> CmuxNextDaemon.JSONValue {
        try JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: JSONEncoder().encode(Params(id: id, patch: Patch(setSecrets: secrets))))
    }

    /// A Cloud op's answer as the Settings page reads it, encoded off the main actor.
    @concurrent nonisolated public static func answerJSON(_ answer: CmuxNextDaemon.JSONValue) async throws -> Data {
        try JSONEncoder().encode(answer)
    }

    private nonisolated struct Patch: Encodable, Sendable {
        let setSecrets: [CloudEnvironmentSecretWrite]
        enum CodingKeys: String, CodingKey { case setSecrets = "set_secrets" }
    }

    private nonisolated struct Params: Encodable, Sendable {
        let id: String
        let patch: Patch
    }
}

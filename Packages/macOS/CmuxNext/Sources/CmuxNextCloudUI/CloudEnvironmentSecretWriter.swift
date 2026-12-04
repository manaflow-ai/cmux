public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation

/// The secrets Settings' Cloud Environments card writes after a Save, on an environment of the composer's store
/// (`/v1/cloud-environments`): each secret's value and hosts go through the daemon's `cloud-environment update`
/// (`set_secrets`), the request the composer's Environment editor sends, never through `cloud.environment.set`.
public struct CloudEnvironmentSecretWriter {
    public init() {}
    /// Why the write could not start: no daemon connection or no platform address yet.
    public struct Unavailable: LocalizedError {
        public var errorDescription: String? { "Cloud isn't connected yet." }
    }

    /// The card's `WriteSecrets`: CONNECTION read when it runs; the bearer is a fresh access token for the signed-in
    /// person's team (`cmux auth token`'s), the platform the configuration's.
    @MainActor public static func writer(connection: @escaping @MainActor () -> DaemonConnection?, auth: CloudAuth,
                                         identity: MacInstallIdentity) -> CloudEnvironmentsSettings.WriteSecrets {
        { [weak auth] id, secrets in
            guard let auth, let connection = connection(), let platform = auth.configuration.artifactsAPIBaseURL() else { throw Unavailable() }
            let params = try await params(id: id, secrets: secrets)
            let token = try await identity.accessToken(team: try auth.accessTokenTeam(requested: nil)).accessToken
            _ = try await connection.request(CloudEnvironmentRequest(action: "update", params: params, platformOrigin: platform.absoluteString,
                                                                     accessToken: token),
                                             timeout: .seconds(30))
        }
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

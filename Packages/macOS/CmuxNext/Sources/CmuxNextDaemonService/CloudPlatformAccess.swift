public import CmuxNextAgentPane
public import CmuxNextDaemon
public import Foundation

/// The signed-in team's platform calls through the local daemon, shared by the composer's Cloud environment editor,
/// Settings > Cloud > Cloud Environments and Settings > Environment (the vault). Each input is read at call time, so a
/// sign-out or Cloud turned off between two calls refuses the next one with nothing sent. The app supplies only these
/// reads of its own state; the requests, refusals and answer shapes live here and in the daemon.
@MainActor
public struct CloudPlatformAccess {
    /// Cloud on, callable and signed in: false refuses every call before anything is sent.
    public let allowed: @MainActor () -> Bool
    /// The local daemon that makes the platform call.
    public let connection: @MainActor () -> DaemonConnection?
    /// The platform's origin (the app's Cloud configuration).
    public let platform: @MainActor () -> URL?
    /// The install's access token for the signed-in team, read only once a call is allowed.
    public let accessToken: @MainActor (String?) async throws -> String

    public init(
        allowed: @escaping @MainActor () -> Bool,
        connection: @escaping @MainActor () -> DaemonConnection?,
        platform: @escaping @MainActor () -> URL?,
        accessToken: @escaping @MainActor (String?) async throws -> String
    ) {
        self.allowed = allowed
        self.connection = connection
        self.platform = platform
        self.accessToken = accessToken
    }

    /// One Cloud environment editor request (`cloud.environment.list/get/update/create/derive`), for the composer's
    /// Environment chip and Settings alike, so both edit the same environments.
    public func run(_ request: AgentPaneCloudEnvironmentRequest) async -> [String: Any] {
        await request.run(allowed: allowed(), connection: connection(), platform: platform()) {
            try await accessToken(request.team)
        }
    }

    /// Settings > Environment's vault (``SettingsVault``) over the same calls: the daemon's `vault-env` op with the
    /// platform origin and the signed-in install token.
    public func vault() -> SettingsVault {
        let readConnection = connection, readPlatform = platform, readToken = accessToken
        return SettingsVault(available: allowed) { action, params in
            guard let daemon = readConnection(), let origin = readPlatform() else { throw DaemonError.notConnected }
            return try await daemon.request(
                VaultEnvRequest(action: action, params: params, platformOrigin: origin.absoluteString,
                                accessToken: try await readToken(nil)),
                timeout: .seconds(30))
        }
    }
}

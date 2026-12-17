import CMUXAuthCore
import CmuxAuthRuntime
import Foundation

extension CloudAuth {
    /// The auth runtime's configuration. Its `apiBaseURL` is the cmux web API (`AuthConfig`, `CmuxTeamsAPI`):
    /// the website's origin, where `web/app/api/teams` and the account routes live. The Cloud API origin
    /// answers 404 for every `/api/teams` path, which left each team's role unknown in Settings > Account
    /// and its Details empty (the same split as billing's, cmux issue 59902).
    static func authConfig(_ configuration: CloudConfiguration) -> AuthConfig {
        AuthConfig(
            stack: CMUXAuthConfig(projectId: configuration.stackProjectID, publishableClientKey: configuration.stackPublishableClientKey),
            magicLinkCallbackURL: configuration.authWebOrigin.appendingPathComponent("auth/callback").absoluteString,
            apiBaseURL: configuration.authWebOrigin.absoluteString
        )
    }
}

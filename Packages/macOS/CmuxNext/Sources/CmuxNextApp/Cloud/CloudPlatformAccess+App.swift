import CmuxNextCloud
import CmuxNextDaemonService

extension AppServices {
    /// The composer and Settings use the same signed-in Cloud account.
    @MainActor var cloudPlatformAccess: CloudPlatformAccess {
        CloudPlatformAccess(
            allowed: { [weak self] in
                self.map { !$0.registry.disabledFeatures.contains(.cloud) && $0.cloud.mayCallCloud && $0.cloud.isSignedIn } ?? false
            },
            connection: { [weak self] in self?.machines.local.connection },
            platform: { [weak self] in self?.cloud.configuration.artifactsAPIBaseURL() },
            accessToken: { [weak self] team in
                guard let cloud = self?.cloud else { throw CloudAccessToken.Failure.signedOut }
                let account = cloud.account
                guard team == nil || team == cloud.auth.activeTeam.activeRow?.id else {
                    throw CloudAccessToken.Failure.refused("team_changed")
                }
                let token = try await cloud.installIdentity.accessToken(team: cloud.auth.accessTokenTeam(requested: nil))
                guard cloud.account == account, cloud.isSignedIn,
                      team == nil || team == cloud.auth.activeTeam.activeRow?.id else {
                    throw CloudAccessToken.Failure.refused("team_changed")
                }
                return token.accessToken
            },
            selectTeam: { [weak self] team in
                guard let cloud = self?.cloud else { throw CloudAccessToken.Failure.signedOut }
                try await cloud.auth.activeTeam.select(team)
            }
        )
    }
}

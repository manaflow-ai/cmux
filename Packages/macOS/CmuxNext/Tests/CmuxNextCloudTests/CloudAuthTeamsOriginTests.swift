import CmuxAuthRuntime
@testable import CmuxNextCloud
import Foundation
import Testing

/// The auth runtime's web API (the team API, the account routes) is the website's origin, never the
/// Cloud API's: the Cloud API answers 404 for every `/api/teams` path, so Settings > Account showed
/// "Role unknown" on every team and an empty Details.
@MainActor @Suite struct CloudAuthTeamsOriginTests {
    @Test func theTeamAPIGoesToTheWebsiteOrigin() throws {
        var configuration = CloudConfiguration.unavailable
        configuration.apiBaseURL = try #require(URL(string: "https://cloud-api.fixture.invalid"))
        configuration.authWebOrigin = try #require(URL(string: "https://web.fixture.invalid"))

        let config = CloudAuth.authConfig(configuration)

        #expect(config.apiBaseURL == "https://web.fixture.invalid")
        #expect(config.magicLinkCallbackURL == "https://web.fixture.invalid/auth/callback")
    }
}

import CMUXAuthCore
import Testing
@testable import CmuxAuthRuntime

@Suite struct AuthConfigTests {
    /// Release, Production, TestFlight and AppStore builds (the production Stack project).
    @Test func productionUsesStackWhitelistedCmuxDomain() {
        let config = AuthConfig(environment: .production)

        #expect(config.magicLinkCallbackURL == "https://cmux.com/auth/callback")
        #expect(config.apiBaseURL == "https://cmux.com")
        #expect(config.accountDeletionBaseURL == "https://account-api.cmux.dev")
    }

    @Test func productionIgnoresLocalConfigAPIAndStackOverrides() {
        let config = AuthConfig(
            environment: .production,
            overrides: [
                "ApiBaseURL": "https://cmux-staging.vercel.app",
                "STACK_PROJECT_ID_PROD": "staging-project",
                "STACK_PUBLISHABLE_CLIENT_KEY_PROD": "staging-key",
            ]
        )

        #expect(config.apiBaseURL == "https://cmux.com")
        #expect(config.magicLinkCallbackURL == "https://cmux.com/auth/callback")
        #expect(config.stack.projectId == AuthConfig.productionProjectId)
        #expect(config.stack.publishableClientKey.isEmpty)
    }

    /// Debug, Demo and TestFlightStaging builds (the development Stack project): account deletion
    /// goes to the staging account Worker; every other cmux web API call keeps `apiBaseURL`.
    @Test func developmentDeletesThroughTheStagingAccountWorker() {
        let config = AuthConfig(environment: .development)

        #expect(config.apiBaseURL == "http://localhost:3000")
        #expect(config.accountDeletionBaseURL == "https://account-api-staging.cmux.dev")
    }

    /// The Worker is chosen by the Stack project the tokens belong to, not by `ApiBaseURL`.
    @Test func accountDeletionFollowsTheStackProjectNotTheAPIBaseOverride() {
        let production = AuthConfig(
            stack: CMUXAuthConfig(projectId: AuthConfig.productionProjectId, publishableClientKey: ""),
            magicLinkCallbackURL: "https://cmux.com/auth/callback",
            apiBaseURL: "https://elsewhere.example"
        )
        #expect(production.accountDeletionBaseURL == "https://account-api.cmux.dev")
        #expect(AuthConfig(environment: .production, overrides: ["ApiBaseURL": "https://elsewhere.example"])
            .accountDeletionBaseURL == "https://account-api.cmux.dev")

        let other = AuthConfig(
            stack: CMUXAuthConfig(projectId: "another-project", publishableClientKey: "pck"),
            magicLinkCallbackURL: "https://cmux.com/auth/callback",
            apiBaseURL: "https://cmux.com"
        )
        #expect(other.accountDeletionBaseURL == "https://account-api-staging.cmux.dev")
    }
}

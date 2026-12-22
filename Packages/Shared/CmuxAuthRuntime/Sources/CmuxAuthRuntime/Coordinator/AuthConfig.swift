public import CMUXAuthCore
import Foundation

/// The fully resolved auth configuration handed to the runtime at startup.
///
/// Consolidates the Stack project credentials (from ``CMUXAuthConfig``) with the
/// magic-link callback URL and the cmux web API base URL, so both apps build
/// `StackClientApp` and the push registration service from one value instead of
/// the per-app `AppEnvironment` / `AuthEnvironment` tables. Resolve it once at
/// the composition root via ``init(environment:overrides:)`` (injecting the
/// `LocalConfig.plist` overrides) and inject it down; the type never reads
/// `Bundle.main` itself.
public struct AuthConfig: Equatable, Sendable {
    /// The Stack Auth project + publishable key for the environment.
    public let stack: CMUXAuthConfig
    /// The auth callback URL the magic-link email should target.
    public let magicLinkCallbackURL: String
    /// The base URL of the cmux web API (device-token registration, push).
    public let apiBaseURL: String

    /// The production auth project (cmux.com's sign-in).
    static let productionProjectId = "9790718f-14cd-4f7e-824d-eaf527a82b82"

    /// The account Worker that deletes the account (`DELETE /api/account`) and answers the
    /// pre-delete check (`GET /api/account/deletion-check`). Chosen by the Stack project, because
    /// the Worker accepts only its own project's tokens: production for the production project,
    /// staging for any other (the development project). Every other cmux web API call keeps
    /// ``apiBaseURL``.
    public var accountDeletionBaseURL: String {
        stack.projectId == Self.productionProjectId
            ? Self.productionAccountDeletionBaseURL
            : Self.stagingAccountDeletionBaseURL
    }

    static let productionAccountDeletionBaseURL = "https://account-api.cmux.dev"
    static let stagingAccountDeletionBaseURL = "https://account-api-staging.cmux.dev"

    /// The backend a sign-in error names: `cmux.com` for the production auth
    /// project, else the development backend.
    public var backendName: String {
        stack.projectId == Self.productionProjectId
            ? "cmux.com"
            : String(localized: "auth.backend.development", defaultValue: "the development backend", bundle: .main)
    }

    /// Creates an auth configuration from its resolved parts.
    public init(stack: CMUXAuthConfig, magicLinkCallbackURL: String, apiBaseURL: String) {
        self.stack = stack
        self.magicLinkCallbackURL = magicLinkCallbackURL
        self.apiBaseURL = apiBaseURL
    }

    /// Resolve the configuration for an environment, applying `LocalConfig.plist`
    /// string overrides supplied by the caller.
    ///
    /// - Parameters:
    ///   - environment: The build environment (development for DEBUG, production
    ///     otherwise). Decided by the composition root, not read here.
    ///   - overrides: String overrides (e.g. parsed from a bundled
    ///     `LocalConfig.plist`). Recognized keys: `STACK_PROJECT_ID_DEV/PROD`,
    ///     `STACK_PUBLISHABLE_CLIENT_KEY_DEV/PROD`, and `ApiBaseURL`.
    public init(
        environment: CMUXAuthEnvironment,
        overrides: [String: String] = [:]
    ) {
        let stack = CMUXAuthConfig(
            environment: environment,
            overrides: overrides,
            developmentProjectId: "454ecd03-1db2-4050-845e-4ce5b0cd9895",
            productionProjectId: Self.productionProjectId,
            developmentPublishableClientKey: "pck_xb63160bwe9699vtxfzfj6emmxpafg5mkjrtp6ehzxv5g",
            // Production sends no publishable key: the project does not require one,
            // and a hard-coded key would sign installed apps out when its key set is
            // revoked. The Stack client then omits the header (see APIClient).
            productionPublishableClientKey: ""
        )

        let callbackURL: String
        let defaultAPIBaseURL: String
        switch environment {
        case .development:
            callbackURL = "http://localhost:3000/auth/callback"
            defaultAPIBaseURL = "http://localhost:3000"
        case .production:
            callbackURL = "https://cmux.com/auth/callback"
            defaultAPIBaseURL = "https://cmux.com"
        }

        let apiBaseURL: String
        if environment == .production {
            // Credential-bearing production traffic is pinned to cmux.com,
            // even when stale LocalConfig.plist data is bundled.
            apiBaseURL = defaultAPIBaseURL
        } else if let override = overrides["ApiBaseURL"], !override.isEmpty {
            apiBaseURL = override.hasSuffix("/") ? String(override.dropLast()) : override
        } else {
            apiBaseURL = defaultAPIBaseURL
        }
        self.init(stack: stack, magicLinkCallbackURL: callbackURL, apiBaseURL: apiBaseURL)
    }
}

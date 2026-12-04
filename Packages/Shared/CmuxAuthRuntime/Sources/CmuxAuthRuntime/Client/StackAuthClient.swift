public import CMUXAuthCore
import Foundation
public import StackAuth

/// The production ``AuthClient``, wrapping a Stack Auth `StackClientApp`.
///
/// Constructed once at the app composition root with an injected ``AuthConfig``
/// and `TokenStoreInit`, replacing the deleted `StackAuthApp.shared` singleton.
/// The wrapped `StackClientApp` is an actor, so this conformer is `Sendable` and
/// safe to inject as `any AuthClient`.
public struct StackAuthClient: AuthClient {
    let stack: StackClientApp
    let apiBaseURL: URL?
    /// Whether a sign-out leaves the server session of this refresh token alone (``revokeSession(accessToken:refreshToken:)``).
    let keepsServerSession: (@Sendable (_ refreshToken: String) async -> Bool)?
    /// The token store's failed-read count (``AuthClient/tokenReadFailureCount()``),
    /// when the store is one of ours that reports it.
    let tokenReadFailures: (@Sendable () async -> UInt64)?
    /// Makes the token store re-read its backing (``StackAuthTokenStoreProtocol/reloadFromBacking()``), when
    /// the store is one of ours: a rejected refresh then retries once with a session another process stored.
    let reloadTokenStore: (@Sendable () async -> Void)?

    /// Wrap a Stack client app.
    /// - Parameters:
    ///   - stack: The configured Stack client to delegate to.
    ///   - tokenStore: The store `stack` was built over, when it is one of
    ///     ours: its failed reads are reported so a keychain error is never
    ///     read as a signed-out store.
    public init(stack: StackClientApp, tokenStore: (any StackAuthTokenStoreProtocol)? = nil) {
        self.init(stack: stack, apiBaseURL: nil, keepsServerSession: nil,
                  tokenReadFailures: Self.failedReadCounter(of: tokenStore),
                  reloadTokenStore: Self.reloader(of: tokenStore))
    }

    private static func reloader(ofStoreInit tokenStore: TokenStoreInit) -> (@Sendable () async -> Void)? {
        guard case .custom(let store) = tokenStore else { return nil }
        return reloader(of: store as? any StackAuthTokenStoreProtocol)
    }

    private static func reloader(of store: (any StackAuthTokenStoreProtocol)?) -> (@Sendable () async -> Void)? {
        guard let store else { return nil }
        return { await store.reloadFromBacking() }
    }

    private static func failedReadCounter(
        of store: (any StackAuthTokenStoreProtocol)?
    ) -> (@Sendable () async -> UInt64)? {
        guard let store else { return nil }
        let reader: @Sendable () async -> UInt64 = {
            await store.tokenReadFailureCount()
        }
        return reader
    }

    private init(stack: StackClientApp, apiBaseURL: URL?,
                 keepsServerSession: (@Sendable (_ refreshToken: String) async -> Bool)?,
                 tokenReadFailures: (@Sendable () async -> UInt64)?,
                 reloadTokenStore: (@Sendable () async -> Void)?) {
        self.stack = stack
        self.apiBaseURL = apiBaseURL
        self.keepsServerSession = keepsServerSession
        self.tokenReadFailures = tokenReadFailures
        self.reloadTokenStore = reloadTokenStore
    }

    /// Build a Stack client from resolved config and a token-store choice.
    ///
    /// - Parameters:
    ///   - config: The resolved auth configuration (project id + publishable key).
    ///   - tokenStore: Where Stack persists tokens. App composition selects
    ///     a store scoped to the installed app and authentication environment.
    ///   - oauthBrowserSessionPrivacy: Whether OAuth may reuse Safari cookies.
    ///   - baseURL: Stack API origin. Defaults to Stack's production API.
    ///   - noAutomaticPrefetch: Disables Stack project prefetch when the host
    ///     owns startup sequencing.
    ///   - keepsServerSession: True for a refresh token whose server session another app
    ///     shares (``ImportingTokenStore/isShared(refreshToken:)``): a sign-out then clears only
    ///     this app's copy and leaves the session, and so the other app, signed in.
    public init(
        config: AuthConfig,
        tokenStore: TokenStoreInit,
        oauthBrowserSessionPrivacy: OAuthBrowserSessionPrivacy = .shared,
        baseURL: String = "https://api.stack-auth.com",
        noAutomaticPrefetch: Bool = false,
        keepsServerSession: (@Sendable (_ refreshToken: String) async -> Bool)? = nil
    ) {
        self.init(
            stack: StackClientApp(
                projectId: config.stack.projectId,
                publishableClientKey: config.stack.publishableClientKey,
                baseUrl: baseURL,
                tokenStore: tokenStore,
                noAutomaticPrefetch: noAutomaticPrefetch,
                oauthBrowserSessionPrivacy: oauthBrowserSessionPrivacy
            ),
            apiBaseURL: URL(string: config.apiBaseURL),
            keepsServerSession: keepsServerSession,
            tokenReadFailures: Self.failedReadCounter(ofStoreInit: tokenStore),
            reloadTokenStore: Self.reloader(ofStoreInit: tokenStore)
        )
    }

    private static func failedReadCounter(ofStoreInit tokenStore: TokenStoreInit) -> (@Sendable () async -> UInt64)? {
        guard case .custom(let store) = tokenStore else { return nil }
        return failedReadCounter(of: store as? any StackAuthTokenStoreProtocol)
    }

    public func tokenReadFailureCount() async -> UInt64 {
        await tokenReadFailures?() ?? 0
    }

    public func accessToken() async -> String? {
        await stack.getAccessToken()
    }

    /// Resolves access with typed cancellation/deadline failures when supported.
    /// - Parameter forceRefresh: Bypasses the cached token after server rejection.
    /// - Returns: A usable access token, or `nil` when unavailable.
    /// - Throws: Cancellation or a classified transient refresh failure.
    ///
    /// A resolve that ends with no access token (the refresh was rejected, or another process replaced the
    /// session meanwhile) retries once with the newest stored session before anyone signs out: an update's
    /// overlapping instance or a helper may have stored a working session this process has not read yet.
    public func resolvedAccessToken(forceRefresh: Bool) async throws -> String? {
        let used = await stack.getRefreshToken()
        let pair = await stack.resolvedTokenPair(forceRefresh: forceRefresh)
        try Task.checkCancellation()
        if pair.accessToken == nil, pair.refreshFailure == nil || pair.refreshFailure == .sessionChanged,
           let reloadTokenStore {
            await reloadTokenStore()
            if let newest = await stack.getRefreshToken(), !newest.isEmpty, newest != used {
                return try Self.accessToken(of: await stack.resolvedTokenPair(forceRefresh: false))
            }
        }
        return try Self.accessToken(of: pair)
    }

    private static func accessToken(of pair: TokenPair) throws -> String? {
        try Task.checkCancellation()
        switch pair.refreshFailure {
        case .cancelled, .sessionChanged: throw CancellationError()
        case .timedOut: throw AuthError.timedOut
        case nil: return pair.accessToken
        }
    }

    public func refreshToken() async -> String? {
        await stack.getRefreshToken()
    }

    public func forceRefreshAccessToken() async -> String? {
        await stack.fetchNewAccessToken()
    }

    public func currentUser(throwOnMissing: Bool) async throws -> CMUXAuthUser? {
        guard let user = try await stack.getUser(or: throwOnMissing ? .throw : .returnNull) else {
            return nil
        }
        return await Self.mapped(user)
    }

    public func listTeams() async throws -> [CMUXAuthTeam] {
        // Stack answers nil for every failure, including a dropped or timed-out
        // `/users/me`. Throw so the coordinator retries instead of recording a
        // signed-in account as having no teams.
        guard let user = try await stack.getUser(or: .throw) else {
            throw AuthClientError.userUnavailable
        }
        let teams = try await user.listTeams()
        var summaries: [CMUXAuthTeam] = []
        summaries.reserveCapacity(teams.count)
        for team in teams {
            // A cmux VM personal tenant is no team (CMUX-380): never listed, so never the selection either.
            if await team.cmuxVmPersonalTenant { continue }
            summaries.append(CMUXAuthTeam(id: team.id, displayName: await team.displayName, plan: await team.cmuxPlan))
        }
        return summaries
    }

    public func selectedTeamID() async throws -> String? {
        guard let user = try await stack.getUser(or: .returnNull) else { return nil }
        return await user.selectedTeam?.id
    }

    public func setSelectedTeam(id: String?) async throws {
        guard let user = try await stack.getUser(or: .returnNull) else {
            throw AuthClientError.unsupported
        }
        try await user.setSelectedTeam(id: id)
    }

    public func createTeam(displayName: String) async throws -> CMUXAuthTeam {
        // The cmux team API makes the creator the team's admin; the sign-in
        // service alone serves only builds with no cmux backend.
        if let teamsAPI { return try await teamsAPI.create(displayName: displayName) }
        guard let user = try await stack.getUser(or: .returnNull) else {
            throw AuthClientError.unsupported
        }
        let team = try await user.createTeam(displayName: displayName)
        return CMUXAuthTeam(
            id: team.id,
            displayName: await team.displayName
        )
    }

    public func sendMagicLinkEmail(email: String, callbackURL: String) async throws -> String {
        try await stack.sendMagicLinkEmail(email: email, callbackUrl: callbackURL)
    }

    public func signInWithMagicLink(code: String) async throws {
        try await stack.signInWithMagicLink(code: code)
    }

    public func signInWithCredential(email: String, password: String) async throws {
        try await stack.signInWithCredential(email: email, password: password)
    }

    public func signInWithOAuth(provider: String, anchor: any AuthPresentationAnchoring) async throws {
#if canImport(AuthenticationServices)
        try await stack.signInWithOAuth(provider: provider, presentationContextProvider: anchor)
#else
        throw AuthClientError.unsupported
#endif
    }

    /// The access token exactly as stored: a raw read, no freshness check,
    /// no network refresh. See ``AuthClient/storedAccessToken()``.
    public func storedAccessToken() async -> String? {
        await stack.getStoredAccessToken()
    }

    /// Clear the locally persisted Stack session unconditionally, with no
    /// network call. See ``AuthClient/clearLocalSession()``.
    public func clearLocalSession() async {
        await stack.clearStoredTokens()
    }

    /// Compare-and-clear the locally persisted Stack session, atomic at the
    /// SDK token store. See
    /// ``AuthClient/clearLocalSession(ifRefreshTokenMatches:)``.
    public func clearLocalSession(ifRefreshTokenMatches refreshToken: String) async {
        await stack.clearStoredTokens(ifRefreshTokenEquals: refreshToken)
    }

    /// Revoke the server-side session the captured token pair authenticates,
    /// through an ephemeral token store that never writes to the app's real
    /// keychain. See ``AuthClient/revokeSession(accessToken:refreshToken:)``.
    public func revokeSession(accessToken: String?, refreshToken: String?) async throws {
        // Nothing to authenticate the DELETE with; skip the round trip.
        guard accessToken != nil || refreshToken != nil else { return }
        if let refreshToken, let keepsServerSession, await keepsServerSession(refreshToken) { return }
        try await stack.revokeSession(accessToken: accessToken, refreshToken: refreshToken)
    }

    /// A likely-valid access token for an explicit captured pair, resolved
    /// without touching local token storage. See
    /// ``AuthClient/freshAccessToken(accessToken:refreshToken:)``.
    public func freshAccessToken(accessToken: String?, refreshToken: String) async -> String? {
        await stack.likelyValidAccessToken(accessToken: accessToken, refreshToken: refreshToken)
    }

    private static func mapped(_ user: CurrentUser) async -> CMUXAuthUser {
        let id = await user.id
        let email = await user.primaryEmail
        let name = await user.displayName
        let profileImageURL = await user.profileImageUrl
        let demonstrationContentEnabled = await user.cmuxDemonstrationContentEnabled
        return CMUXAuthUser(
            id: id,
            primaryEmail: email,
            displayName: name,
            profileImageURL: profileImageURL,
            demonstrationContentEnabled: demonstrationContentEnabled
        )
    }
}

extension CurrentUser {
    /// Resolves the server-written demonstration-content flag inside the
    /// user actor, so the non-`Sendable` metadata dictionary never crosses an
    /// isolation boundary. See
    /// ``CMUXAuthUser/demonstrationContentEnabled(fromClientReadOnlyMetadata:)``.
    var cmuxDemonstrationContentEnabled: Bool {
        CMUXAuthUser.demonstrationContentEnabled(
            fromClientReadOnlyMetadata: clientReadOnlyMetadata
        )
    }
}

extension Team {
    /// The team's plan id, read inside the team actor so the non-`Sendable` metadata dictionary
    /// never crosses an isolation boundary (``CMUXAuthTeam/plan(fromClientReadOnlyMetadata:)``).
    var cmuxPlan: String? {
        CMUXAuthTeam.plan(fromClientReadOnlyMetadata: clientReadOnlyMetadata)
    }

    /// Whether this is a cmux VM personal tenant (``CMUXAuthTeam/isVmPersonalTenant(clientReadOnlyMetadata:)``).
    var cmuxVmPersonalTenant: Bool {
        CMUXAuthTeam.isVmPersonalTenant(clientReadOnlyMetadata: clientReadOnlyMetadata)
    }
}

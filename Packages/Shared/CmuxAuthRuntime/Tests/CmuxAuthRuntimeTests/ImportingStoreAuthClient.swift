import CMUXAuthCore
import Foundation
@testable import CmuxAuthRuntime

/// An ``AuthClient`` whose tokens are an ``ImportingTokenStore``'s, as `StackAuthClient`'s are: every token read
/// waits for the store's one import, so a source that answers late holds the launch restore's probe. The store
/// holds a session when it holds a refresh token; the user is then `user`.
actor ImportingStoreAuthClient: AuthClient {
    let store: ImportingTokenStore
    private let user: CMUXAuthUser
    private(set) var accessReads = 0

    init(store: ImportingTokenStore, user: CMUXAuthUser) {
        self.store = store
        self.user = user
    }

    func accessToken() async -> String? {
        accessReads += 1
        return await store.getStoredAccessToken()
    }

    func refreshToken() async -> String? { await store.getStoredRefreshToken() }
    func forceRefreshAccessToken() async -> String? { await store.getStoredAccessToken() }
    func currentUser(throwOnMissing: Bool) async throws -> CMUXAuthUser? {
        await store.getStoredRefreshToken() == nil ? nil : user
    }
    func listTeams() async throws -> [CMUXAuthTeam] { [] }
    func sendMagicLinkEmail(email: String, callbackURL: String) async throws -> String { "nonce" }
    func signInWithMagicLink(code: String) async throws {}
    func signInWithCredential(email: String, password: String) async throws {}
    func signInWithOAuth(provider: String, anchor: any AuthPresentationAnchoring) async throws {}
    func storedAccessToken() async -> String? { await store.getStoredAccessToken() }
    func clearLocalSession() async { await store.clearTokens() }
    func clearLocalSession(ifRefreshTokenMatches refreshToken: String) async {
        await store.clearTokensIfCurrent(accessToken: nil, refreshToken: refreshToken)
    }
    func revokeSession(accessToken: String?, refreshToken: String?) async throws {}
    func freshAccessToken(accessToken: String?, refreshToken: String) async -> String? { accessToken }
}

import CMUXAuthCore
import Foundation
import Testing
@testable import CmuxAuthRuntime

/// ``AuthCoordinator/lastSignOut`` says how each sign-out happened, so the app can tell a session that
/// ended on its own (revoked or expired: say so, ask to sign in) from the person's own sign-out (I29).
@MainActor
@Suite struct AuthCoordinatorSignOutRecordTests {
    private func signedInCoordinator(client: FakeAuthClient) async throws -> AuthCoordinator {
        let store = FakeKeyValueStore()
        let coordinator = AuthCoordinator(
            client: client,
            sessionCache: CMUXAuthSessionCache(keyValueStore: store, key: "has_tokens"),
            userCache: CMUXAuthIdentityStore(keyValueStore: store, key: "cached_user"),
            teamSelection: CMUXAuthTeamSelectionStore(keyValueStore: store, key: "selected_team"),
            anchor: FakeAnchor(),
            config: .test,
            launch: .plain(),
            isOnline: { true }
        )
        try await coordinator.signInWithPassword(email: "a@b.com", password: "pw")
        #expect(coordinator.isAuthenticated)
        #expect(coordinator.lastSignOut == nil)
        return coordinator
    }

    @Test func aRejectedForcedRefreshIsASessionThatEndedOnItsOwn() async throws {
        let client = FakeAuthClient(user: CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A"))
        let coordinator = try await signedInCoordinator(client: client)
        var reported: [AuthSignOutRecord] = []
        coordinator.onSignOut = { reported.append($0) }

        // The SDK definitively rejected the refresh token and cleared the store.
        await client.setForceRefreshResult(nil)
        await client.setTokens(access: nil, refresh: nil)
        await #expect(throws: AuthError.unauthorized) {
            _ = try await coordinator.forceRefreshAccessToken()
        }

        #expect(coordinator.isAuthenticated == false)
        #expect(coordinator.lastSignOut?.ending == .sessionEnded)
        #expect(coordinator.lastSignOut?.reason == "forced token refresh failed and no refresh token survives")
        #expect(reported.map(\.ending) == [.sessionEnded])
    }

    @Test func anAccessTokenThatCannotBeMintedIsASessionThatEndedOnItsOwn() async throws {
        let client = FakeAuthClient(user: CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A"))
        let coordinator = try await signedInCoordinator(client: client)
        await client.setTokens(access: nil, refresh: nil)
        await #expect(throws: AuthError.unauthorized) {
            _ = try await coordinator.accessToken()
        }
        #expect(coordinator.lastSignOut?.ending == .sessionEnded)
    }

    /// `currentTokens()` backs every Cloud request and the iPhone host. A revoke it finds signs the app out;
    /// before, the store was cleared while the app stayed "signed in" and said nothing (I29 path f).
    @Test func aCloudTokenReadThatFindsTheSessionRevokedIsASessionThatEndedOnItsOwn() async throws {
        let client = FakeAuthClient(user: CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A"))
        let coordinator = try await signedInCoordinator(client: client)
        var reported: [AuthSignOutRecord] = []
        coordinator.onSignOut = { reported.append($0) }

        // The auth service definitively rejects the refresh token; the SDK clears the store.
        await client.setRejectsRefreshOnAccess(true)
        await #expect(throws: AuthError.unauthorized) {
            _ = try await coordinator.currentTokens()
        }

        #expect(coordinator.isAuthenticated == false)
        #expect(coordinator.lastSignOut?.ending == .sessionEnded)
        #expect(coordinator.lastSignOut?.reason == "cloud token read failed and no refresh token survives")
        #expect(reported.map(\.ending) == [.sessionEnded])

        // A later Cloud read while signed out is refused and records no second sign-out.
        await #expect(throws: AuthError.unauthorized) {
            _ = try await coordinator.currentTokens()
        }
        #expect(reported.count == 1)
    }

    @Test func aCloudTokenReadThatFailsTransientlyKeepsTheSession() async throws {
        let client = FakeAuthClient(user: CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A"))
        let coordinator = try await signedInCoordinator(client: client)
        // No access token came back, but the refresh token survives: offline, or the service was down.
        await client.setTokens(access: nil, refresh: "refresh")
        await #expect(throws: AuthError.networkError) {
            _ = try await coordinator.currentTokens()
        }
        #expect(coordinator.isAuthenticated)
        #expect(coordinator.lastSignOut == nil)
    }

    /// A mock-data launch (UI tests, previews) is "signed in" to a mock account with no stored session; a Cloud
    /// read there is refused as before and never signs the mock account out.
    @Test func aCloudTokenReadInAMockDataLaunchKeepsTheMockAccount() async throws {
        let store = FakeKeyValueStore()
        let coordinator = AuthCoordinator(
            client: FakeAuthClient(),
            sessionCache: CMUXAuthSessionCache(keyValueStore: store, key: "has_tokens"),
            userCache: CMUXAuthIdentityStore(keyValueStore: store, key: "cached_user"),
            teamSelection: CMUXAuthTeamSelectionStore(keyValueStore: store, key: "selected_team"),
            anchor: FakeAnchor(),
            config: .test,
            launch: AuthLaunchOptions(clearAuthRequested: false, mockDataEnabled: true, environment: [:],
                                      includesDevAuth: false),
            isOnline: { true }
        )
        coordinator.start()
        await coordinator.awaitBootstrapped()
        #expect(coordinator.isAuthenticated)

        await #expect(throws: AuthError.unauthorized) {
            _ = try await coordinator.currentTokens()
        }
        #expect(coordinator.isAuthenticated)
        #expect(coordinator.lastSignOut == nil)
    }

    @Test func thePersonSigningOutIsDeliberate() async throws {
        let client = FakeAuthClient(user: CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A"))
        let coordinator = try await signedInCoordinator(client: client)
        var reported: [AuthSignOutRecord] = []
        coordinator.onSignOut = { reported.append($0) }

        await coordinator.signOut()

        #expect(coordinator.isAuthenticated == false)
        #expect(coordinator.lastSignOut?.ending == .deliberate)
        #expect(reported.map(\.ending) == [.deliberate])
    }

    @Test func aTransientFailureRecordsNoSignOut() async throws {
        let client = FakeAuthClient(user: CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A"))
        let coordinator = try await signedInCoordinator(client: client)
        await client.setForceRefreshResult(nil)
        await client.setTokens(access: nil, refresh: "refresh")
        await #expect(throws: AuthError.networkError) {
            _ = try await coordinator.forceRefreshAccessToken()
        }
        #expect(coordinator.isAuthenticated)
        #expect(coordinator.lastSignOut == nil)
    }
}

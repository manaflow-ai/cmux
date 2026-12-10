import CMUXAuthCore
import Foundation
import Testing
@testable import CmuxAuthRuntime

/// Leo, 12-10: "i was also slightly concerned about logging in and out as a cmux account new user
/// type thing logged in or out." A session that ends by itself (its credentials died, the server
/// refused it) must say why (``AuthCoordinator/sessionEndReason``) so the app can ask the person to
/// sign in again instead of signing them out with no word; the person's own Sign out says nothing.
/// A session kept from the cache because its check found no verdict (offline) stays signed in and
/// says it is unverified (``AuthCoordinator/isSessionUnverified``) until a check succeeds.
@MainActor
@Suite struct AuthCoordinatorSessionEndTests {
    private func makeCoordinator(client: FakeAuthClient, store: FakeKeyValueStore = FakeKeyValueStore()) -> AuthCoordinator {
        AuthCoordinator(
            client: client,
            sessionCache: CMUXAuthSessionCache(keyValueStore: store, key: "has_tokens"),
            userCache: CMUXAuthIdentityStore(keyValueStore: store, key: "cached_user"),
            teamSelection: CMUXAuthTeamSelectionStore(keyValueStore: store, key: "selected_team"),
            anchor: FakeAnchor(),
            config: .test,
            launch: .plain()
        )
    }

    private let user = CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A")

    @Test func refusedRefreshTokenEndsTheSessionAsExpired() async throws {
        let client = FakeAuthClient(user: user, signInRefreshToken: "refresh")
        let coordinator = makeCoordinator(client: client)
        try await coordinator.signInWithPassword(email: "a@b.com", password: "pw")
        #expect(coordinator.sessionEndReason == nil)

        // The SDK refused the refresh token and dropped it; /users/me answers no user.
        await client.setTokens(access: "access", refresh: nil)
        await client.setUser(nil)
        await coordinator.revalidateSession()

        #expect(coordinator.isAuthenticated == false)
        #expect(coordinator.sessionEndReason == .expired)
        #expect(coordinator.sessionEndReason?.endedBySelf == true)

        // The next sign-in clears it.
        await client.setUser(user)
        try await coordinator.signInWithPassword(email: "a@b.com", password: "pw")
        #expect(coordinator.sessionEndReason == nil)
    }

    @Test func serverRefusalWithASurvivingRefreshTokenEndsTheSessionAsRemote() async throws {
        let client = FakeAuthClient(user: user, signInRefreshToken: "refresh")
        let coordinator = makeCoordinator(client: client)
        try await coordinator.signInWithPassword(email: "a@b.com", password: "pw")

        // Revoked elsewhere: the server answers unauthorized while the refresh token is still stored.
        await client.setThrowOnCurrentUser(AuthError.unauthorized)
        await coordinator.revalidateSession()

        #expect(coordinator.isAuthenticated == false)
        #expect(coordinator.sessionEndReason == .remote)
    }

    @Test func thePersonsOwnSignOutAsksNothing() async throws {
        let client = FakeAuthClient(user: user, signInRefreshToken: "refresh")
        let coordinator = makeCoordinator(client: client)
        try await coordinator.signInWithPassword(email: "a@b.com", password: "pw")

        await coordinator.signOut(teardownTimeout: .milliseconds(10))

        #expect(coordinator.isAuthenticated == false)
        #expect(coordinator.sessionEndReason == .signedOut)
        #expect(coordinator.sessionEndReason?.endedBySelf == false)
    }

    @Test func aLaunchWithNoSessionRecordsNoEnd() async {
        let client = FakeAuthClient(user: user, signInRefreshToken: "refresh")
        await client.setTokens(access: nil, refresh: nil)
        let coordinator = makeCoordinator(client: client)
        coordinator.start()
        await coordinator.awaitBootstrapped()

        #expect(coordinator.isAuthenticated == false)
        #expect(coordinator.sessionEndReason == nil)
    }

    @Test func dismissingForgetsTheReason() async throws {
        let client = FakeAuthClient(user: user, signInRefreshToken: "refresh")
        let coordinator = makeCoordinator(client: client)
        try await coordinator.signInWithPassword(email: "a@b.com", password: "pw")
        await client.setThrowOnCurrentUser(AuthError.unauthorized)
        await coordinator.revalidateSession()
        #expect(coordinator.sessionEndReason == .remote)

        coordinator.dismissSessionEndReason()

        #expect(coordinator.sessionEndReason == nil)
    }

    @Test func anOfflineCheckKeepsTheSessionUnverifiedUntilACheckSucceeds() async throws {
        let client = FakeAuthClient(user: user, signInRefreshToken: "refresh")
        let coordinator = makeCoordinator(client: client)
        try await coordinator.signInWithPassword(email: "a@b.com", password: "pw")
        #expect(coordinator.isSessionUnverified == false)

        // Offline: the check fails with no verdict while the refresh token survives.
        await client.setThrowOnCurrentUser(AuthError.networkError)
        await coordinator.revalidateSession()

        #expect(coordinator.isAuthenticated)
        #expect(coordinator.currentUser == user)
        #expect(coordinator.isSessionUnverified)
        #expect(coordinator.sessionEndReason == nil)

        // Back online: Retry (or the next foreground check) verifies it.
        await client.setThrowOnCurrentUser(nil)
        await coordinator.revalidateSession()

        #expect(coordinator.isAuthenticated)
        #expect(coordinator.isSessionUnverified == false)
    }

    @Test func signingOutClearsUnverified() async throws {
        let client = FakeAuthClient(user: user, signInRefreshToken: "refresh")
        let coordinator = makeCoordinator(client: client)
        try await coordinator.signInWithPassword(email: "a@b.com", password: "pw")
        await client.setThrowOnCurrentUser(AuthError.networkError)
        await coordinator.revalidateSession()
        #expect(coordinator.isSessionUnverified)

        await coordinator.signOut(teardownTimeout: .milliseconds(10))

        #expect(coordinator.isSessionUnverified == false)
    }
}

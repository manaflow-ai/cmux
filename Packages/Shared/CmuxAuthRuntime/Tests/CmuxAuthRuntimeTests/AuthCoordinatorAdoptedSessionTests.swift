import CMUXAuthCore
import Foundation
import Testing
@testable import CmuxAuthRuntime

/// A signed-out launch whose token store waits on another app for its first session (cmux NIGHTLY's consent
/// alert: the store's import asks NIGHTLY, and NIGHTLY answers once the person chose Sign In). The launch restore
/// keeps its bound and settles signed out when the answer is late; the session that lands afterwards signs the
/// same launch in through ``AuthCoordinator/restoreAdoptedSession()``, not only the next launch.
@MainActor
@Suite struct AuthCoordinatorAdoptedSessionTests {
    private static let timeouts = AuthTimeouts(interactiveFlow: .seconds(300), network: .seconds(60),
                                               sessionRestore: .seconds(8))
    private static let user = CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A")

    /// The person's answer in NIGHTLY: the store's source waits for it, then hands over NIGHTLY's new session.
    private struct Nightly {
        let asked: TestPhaseSignal
        let answer: TestContinuationBlocker
        let store: ImportingTokenStore

        init() {
            let asked = TestPhaseSignal(), answer = TestContinuationBlocker()
            (self.asked, self.answer) = (asked, answer)
            store = ImportingTokenStore(primary: MemoryStackTokenStore(), sources: [{
                await asked.markStarted()
                await answer.wait()
                return ImportedTokenPair(accessToken: "access-minted", refreshToken: "refresh-minted")
            }], sharesSessions: false)
        }
    }

    private func makeCoordinator(client: any AuthClient, clock: ManualTestClock) -> AuthCoordinator {
        let defaults = FakeKeyValueStore()
        return AuthCoordinator(
            client: client,
            sessionCache: CMUXAuthSessionCache(keyValueStore: defaults, key: "has_tokens"),
            userCache: CMUXAuthIdentityStore(keyValueStore: defaults, key: "cached_user"),
            teamSelection: CMUXAuthTeamSelectionStore(keyValueStore: defaults, key: "selected_team"),
            anchor: FakeAnchor(),
            config: .test,
            launch: .plain(),
            timeouts: Self.timeouts,
            clock: clock
        )
    }

    /// Starts the launch and lets the restore's bound pass while NIGHTLY's alert is still up.
    private func launchPastTheRestoreBound(_ nightly: Nightly) async -> (AuthCoordinator, ImportingStoreAuthClient) {
        let clock = ManualTestClock()
        let client = ImportingStoreAuthClient(store: nightly.store, user: Self.user)
        let coordinator = makeCoordinator(client: client, clock: clock)
        coordinator.start()
        await nightly.asked.waitUntilStarted()
        await clock.waitUntilSleepers()
        clock.advance(by: Self.timeouts.sessionRestore)
        await coordinator.awaitBootstrapped()
        return (coordinator, client)
    }

    @Test func aSessionAdoptedAfterTheRestoreGaveUpSignsThisLaunchIn() async {
        let nightly = Nightly()
        let (coordinator, _) = await launchPastTheRestoreBound(nightly)
        // The 8 s bound still ends the launch restore: no cached user, so the launch is signed out.
        #expect(coordinator.isAuthenticated == false)
        #expect(coordinator.isRestoringSession == false)

        await nightly.answer.release()
        await coordinator.restoreAdoptedSession()

        #expect(coordinator.isAuthenticated)
        #expect(coordinator.currentUser == Self.user)
        #expect(await nightly.store.getStoredRefreshToken() == "refresh-minted")
    }

    /// The bug: the adopted session reached the store, and this launch stayed signed out until the next one.
    @Test func withoutTheRecheckTheLateSessionOnlyReachesTheStore() async {
        let nightly = Nightly()
        let (coordinator, client) = await launchPastTheRestoreBound(nightly)
        await nightly.answer.release()
        #expect(await nightly.store.getStoredRefreshToken() == "refresh-minted")
        for _ in 0..<100 where !coordinator.activeSessionValidations.isEmpty { await Task.yield() }

        #expect(coordinator.isAuthenticated == false)
        #expect(await client.accessReads == 1)
    }

    /// An answer inside the bound signs the launch in through the restore itself; the recheck then does nothing.
    @Test func aSessionInTimeIsTheRestoresAndTheRecheckLeavesItAlone() async {
        let nightly = Nightly()
        await nightly.answer.release()
        let client = ImportingStoreAuthClient(store: nightly.store, user: Self.user)
        let coordinator = makeCoordinator(client: client, clock: ManualTestClock())
        coordinator.start()
        await coordinator.awaitBootstrapped()
        #expect(coordinator.isAuthenticated)
        let reads = await client.accessReads

        await coordinator.restoreAdoptedSession()

        #expect(coordinator.isAuthenticated)
        #expect(await client.accessReads == reads)
    }
}

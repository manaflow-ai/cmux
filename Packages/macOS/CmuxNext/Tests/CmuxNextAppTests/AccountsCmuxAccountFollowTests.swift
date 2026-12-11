import CmuxNextAccounts
import Foundation
import Testing

/// Settings > Accounts follows cmux's sign-in (Leo, 12-10: "i was also slightly concerned about
/// logging in and out as a cmux account new user type thing logged in or out"): a sign-out or
/// sign-in made elsewhere (the sidebar, the palette, the CLI, a session that expired by itself)
/// re-reads the screen once, with no Refresh and no polling.
@MainActor
@Suite struct AccountsCmuxAccountFollowTests {
    private func detections(_ services: MockAccountsServices) -> Int {
        services.calls.filter { $0 == "detect" }.count
    }

    private func settled(_ model: AccountsModel) async {
        for _ in 0..<200 where model.isRefreshing { await Task.yield() }
    }

    /// Waits for `condition` until a deadline (the observation hops to the main actor).
    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func aSignOutElsewhereReReadsTheScreenOnce() async {
        let services = MockAccountsServices()
        let model = AccountsModel(services: services)
        model.refresh()
        await settled(model)
        #expect(detections(services) == 1)

        services.isSignedInToCmux = false
        #expect(await eventually { detections(services) >= 2 }, "a sign-out elsewhere left the screen as it was")
        await settled(model)
        #expect(model.services.activeTeam == nil)

        // The next change's refresh lands right after the first one's: one change re-read the screen once.
        services.isSignedInToCmux = true
        #expect(await eventually { detections(services) >= 3 }, "a sign-in elsewhere left the screen as it was")
        await settled(model)
        #expect(detections(services) == 3, "one change re-read the screen more than once")
    }

    @Test func aChangeOfTheSignInInProgressAloneReadsNothing() async {
        let services = MockAccountsServices()
        let model = AccountsModel(services: services)
        model.refresh()
        await settled(model)

        services.cmuxSignInState = CmuxAccountState(signedIn: false, signingIn: true)
        // A change of who is signed in after it: its refresh is the only one.
        services.isSignedInToCmux = false
        #expect(await eventually { detections(services) >= 2 })
        await settled(model)

        #expect(detections(services) == 2, "a sign-in in progress re-read the screen")
    }

    @Test func nothingIsReadBeforeTheScreensFirstDetection() async {
        let services = MockAccountsServices()
        let model = AccountsModel(services: services)

        services.isSignedInToCmux = false
        // The screen opens: its own first detection is the only one, and the account it read is not read again.
        model.refresh()
        await settled(model)

        #expect(detections(services) == 1)
    }
}

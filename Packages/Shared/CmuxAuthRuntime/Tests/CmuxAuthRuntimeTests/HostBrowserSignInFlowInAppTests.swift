import CMUXAuthCore
import Foundation
import Testing
@testable import CmuxAuthRuntime

/// A sign-in the app opens in its own browser tab: the hosted page opens there
/// (passkeys and the emailed code work in it), and its `<scheme>://auth-callback`
/// comes back in-process. The callback still has to carry the attempt's state.
@MainActor
private final class TabRecorder { var urls: [URL] = [] }

@MainActor
@Suite(.serialized) struct HostBrowserSignInFlowInAppTests {
    private func state(of url: URL?) -> String {
        url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first { $0.name == "cmux_auth_state" }?.value ?? ""
    }

    @Test func anInAppSignInOpensTheTabAndItsCallbackSignsIn() async {
        let user = CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A")
        let harness = HostBrowserSignInFlowHarness(user: user)
        let tabs = TabRecorder()

        let attempt = harness.flow.beginSignIn(openingWith: { tabs.urls.append($0); return true })
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }

        #expect(harness.factory.sessions.isEmpty)
        #expect(harness.openedURLs.isEmpty)
        #expect(tabs.urls.count == 1)
        let callbackState = state(of: tabs.urls.first)
        #expect(!callbackState.isEmpty)

        #expect(await harness.flow.handleCallbackURL(harness.callbackURL(state: callbackState)))
        #expect(await attempt.value)
        #expect(harness.coordinator.isAuthenticated)
    }

    @Test func anInAppCallbackWithAnotherStateIsRejected() async {
        let harness = HostBrowserSignInFlowHarness(user: CMUXAuthUser(id: "u1", primaryEmail: nil, displayName: nil))
        let tabs = TabRecorder()

        _ = harness.flow.beginSignIn(openingWith: { tabs.urls.append($0); return true })
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }

        #expect(await harness.flow.handleCallbackURL(harness.callbackURL(state: "not-the-attempts-state")) == false)
        #expect(!harness.coordinator.isAuthenticated)
        harness.flow.cancelSignIn()
    }

    /// What a tab may hand over: the waiting attempt's state only, and nothing once it was used or cancelled.
    @Test func onlyTheWaitingAttemptsStateIsAwaited() async {
        let harness = HostBrowserSignInFlowHarness(user: CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A"))
        let tabs = TabRecorder()
        let open: @MainActor (URL) -> Bool = { tabs.urls.append($0); return true }
        #expect(!harness.flow.awaitsCallback(harness.fallbackCallbackURL()), "no sign-in runs")

        let attempt = harness.flow.beginSignIn(openingWith: open)
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }
        let callback = harness.callbackURL(state: state(of: tabs.urls.first))
        #expect(harness.flow.awaitsCallback(callback))
        #expect(!harness.flow.awaitsCallback(harness.callbackURL(state: "wrong")))
        #expect(!harness.flow.awaitsCallback(harness.fallbackCallbackURL()), "a missing state")
        #expect(await harness.flow.handleCallbackURL(callback))
        #expect(await attempt.value)
        #expect(!harness.flow.awaitsCallback(callback), "a used state")

        _ = harness.flow.beginSignIn(selectAccount: true, openingWith: open)
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }
        #expect(tabs.urls.count == 2)
        let second = harness.callbackURL(state: state(of: tabs.urls.last))
        #expect(harness.flow.awaitsCallback(second))
        harness.flow.cancelSignIn()
        #expect(!harness.flow.awaitsCallback(second), "after Cancel")
    }

    /// No window to open a tab in: the page opens in the default browser instead.
    @Test func aTabThatCannotOpenFallsBackToTheDefaultBrowser() async {
        let user = CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A")
        let harness = HostBrowserSignInFlowHarness(user: user)

        let attempt = harness.flow.beginSignIn(openingWith: { _ in false })
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }

        #expect(harness.openedURLs.count == 1)
        let callbackState = state(of: harness.openedURLs.first)
        #expect(await harness.flow.handleCallbackURL(harness.callbackURL(state: callbackState)))
        #expect(await attempt.value)
    }

    /// A build whose answer macOS would give to another app never opens the default browser (``openExternalURL`` says
    /// no): with no window for the page the attempt fails, at the first Sign In and at a later one, and a new one works.
    @Test func withNoWindowAndNoDefaultBrowserTheSignInFailsAndANewOneWorks() async {
        let user = CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A")
        let harness = HostBrowserSignInFlowHarness(user: user, openSucceeds: false)
        let tabs = TabRecorder()
        var window = false
        let open: @MainActor (URL) -> Bool = { if window { tabs.urls.append($0) }; return window }

        #expect(await harness.flow.beginSignIn(openingWith: open).value == false)
        #expect(harness.flow.lastFailure == .browserSignInFailed("browser_open_failed"))
        #expect(!harness.flow.isSigningIn)

        window = true
        _ = harness.flow.beginSignIn(openingWith: open)
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }
        #expect(tabs.urls.count == 1 && harness.flow.lastFailure == nil)
        // Sign In again after every window closed: the waiting page cannot show again.
        window = false
        _ = harness.flow.beginSignIn(openingWith: open)
        for _ in 0..<200 where harness.flow.isSigningIn { await Task.yield() } // bounded: a parked attempt would wait minutes
        #expect(!harness.flow.isSigningIn, "the sign-in waits for a page nobody sees")
        #expect(harness.flow.lastFailure == .browserSignInFailed("browser_open_failed"))

        window = true
        let last = harness.flow.beginSignIn(openingWith: open)
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }
        #expect(tabs.urls.count == 2)
        #expect(await harness.flow.handleCallbackURL(harness.callbackURL(state: state(of: tabs.urls.last))))
        #expect(await last.value)
    }

    /// A second Sign In while the first page waits shows the page again, in the same attempt; reusing it
    /// silently left every later Sign In a no-op (onboarding probe `gui.np_sign_in.no_effect`).
    @Test func aSecondSignInShowsTheWaitingPageAgainInTheSameAttempt() async {
        let user = CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A")
        let harness = HostBrowserSignInFlowHarness(user: user)
        let tabs = TabRecorder()
        let open: @MainActor (URL) -> Bool = { tabs.urls.append($0); return true }

        let first = harness.flow.beginSignIn(openingWith: open)
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }
        #expect(tabs.urls.count == 1)

        _ = harness.flow.beginSignIn(openingWith: open)
        #expect(tabs.urls.count == 2)
        let callbackState = state(of: tabs.urls.last)
        #expect(callbackState == state(of: tabs.urls.first))
        #expect(await harness.flow.handleCallbackURL(harness.callbackURL(state: callbackState)))
        #expect(await first.value)
    }

    /// The same for the default browser: a second Sign In opens the waiting page there again.
    @Test func aSecondDefaultBrowserSignInOpensThePageAgain() async {
        let harness = HostBrowserSignInFlowHarness(user: CMUXAuthUser(id: "u1", primaryEmail: nil, displayName: nil))

        _ = harness.flow.beginSignIn(inDefaultBrowser: true)
        await harness.waitForCondition { harness.flow.signInIsSlow || !harness.flow.isSigningIn }
        #expect(harness.openedURLs.count == 1)

        _ = harness.flow.beginSignIn(inDefaultBrowser: true)
        #expect(harness.openedURLs.count == 2)
        harness.flow.cancelSignIn()
    }

    /// The person is on the app's own sign-in tab (a passkey on their phone, a second factor): the attempt keeps
    /// its full deadline instead of the 5-minute wait for a page handed to another browser. Ending it there
    /// showed "Sign-in did not finish" in Settings beside the page they were still signing in on.
    @Test func anInAppSignInOutlastsTheDefaultBrowserHandoffWait() async {
        let clock = ManualTestClock()
        let harness = HostBrowserSignInFlowHarness(browserAttemptTimeout: 10 * 60, clock: clock)
        let tabs = TabRecorder()

        let attempt = harness.flow.beginSignIn(selectAccount: true, openingWith: { tabs.urls.append($0); return true })
        await harness.waitForCondition { harness.flow.signInIsSlow }
        await clock.waitUntilSleepers(count: 1)
        clock.advance(by: .seconds(5 * 60))
        await Task.yield()

        #expect(harness.flow.isSigningIn)
        #expect(harness.flow.isPresentingSignIn)
        #expect(harness.flow.lastFailure == nil)

        clock.advance(by: .seconds(5 * 60))
        #expect(await attempt.value == false)
        #expect(harness.flow.lastFailure == .browserSignInFailed("browser_timeout"))
    }

    /// The deadline ends the wait, not the sign-in: finishing on the still-open page afterwards signs in and
    /// clears the timeout failure instead of rejecting the callback as unknown.
    @Test func finishingOnTheTabAfterTheDeadlineStillSignsIn() async {
        let clock = ManualTestClock()
        let user = CMUXAuthUser(id: "u1", primaryEmail: "a@b.com", displayName: "A")
        let harness = HostBrowserSignInFlowHarness(user: user, browserAttemptTimeout: 10 * 60, clock: clock)
        let tabs = TabRecorder()

        let attempt = harness.flow.beginSignIn(openingWith: { tabs.urls.append($0); return true })
        await harness.waitForCondition { harness.flow.signInIsSlow }
        await clock.waitUntilSleepers(count: 1)
        clock.advance(by: .seconds(10 * 60))
        #expect(await attempt.value == false)
        #expect(harness.flow.lastFailure == .browserSignInFailed("browser_timeout"))

        #expect(await harness.flow.handleCallbackURL(harness.callbackURL(state: state(of: tabs.urls.first))))
        #expect(harness.coordinator.isAuthenticated)
        #expect(harness.flow.lastFailure == nil)
    }

    /// Cancel still revokes the page: a callback after it never signs in.
    @Test func aCallbackAfterCancelIsStillRejected() async {
        let harness = HostBrowserSignInFlowHarness(user: CMUXAuthUser(id: "u1", primaryEmail: nil, displayName: nil))
        let tabs = TabRecorder()

        _ = harness.flow.beginSignIn(openingWith: { tabs.urls.append($0); return true })
        await harness.waitForCondition { harness.flow.signInIsSlow }
        harness.flow.cancelSignIn()

        #expect(await harness.flow.handleCallbackURL(harness.callbackURL(state: state(of: tabs.urls.first))) == false)
        #expect(!harness.coordinator.isAuthenticated)
    }
}

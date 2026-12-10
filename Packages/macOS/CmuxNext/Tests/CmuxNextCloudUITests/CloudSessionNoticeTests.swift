import AppKit
@testable import CmuxNextCloudUI
import CmuxNextDesign
import Foundation
import Observation
import Testing

/// Leo, 12-10: "i was also slightly concerned about logging in and out as a cmux account new user
/// type thing logged in or out." A session that ended by itself shows "Your cmux session expired"
/// with Sign In (the one sign-in entry); an offline launch keeps the person signed in and says the
/// session could not be verified, with Retry; the person's own Sign out shows nothing.
@MainActor @Suite(.serialized)
struct CloudSessionNoticeTests {
    @MainActor private final class RecordingHost: CmuxToastHosting {
        func show(_ toasts: [CmuxToastShown], in window: NSWindow, center: CmuxToastCenter) {}
    }

    @MainActor @Observable private final class FakeSession: CloudSessionSource {
        var isSignedIn = true
        var sessionEndedBySelf = false
        var isSessionUnverified = false
        var signIns = 0
        var dismissals = 0
        var verifications = 0
        /// What a check finds: true, the server answered.
        var serverAnswers = true

        func beginSignIn(selectAccount: Bool) -> Task<Bool, Never> {
            signIns += 1
            return Task { false }
        }

        func dismissSessionEnd() {
            dismissals += 1
            sessionEndedBySelf = false
        }

        func verifySession() async {
            verifications += 1
            if serverAnswers { isSessionUnverified = false }
        }
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private static func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func anExpiredSessionAsksToSignInAgainAndSignInOpensTheSignIn() async {
        let window = makeWindow()
        defer { window.close() }
        let toasts = CmuxToastCenter(host: RecordingHost())
        let session = FakeSession()
        let notice = CloudSessionNotice(source: session, toasts: toasts, window: { window })
        let following = notice.start()
        defer { following.cancel(); notice.stop() }
        #expect(toasts.toasts(in: window).isEmpty, "a live session shows a notice")

        // The refresh token was refused: the session ended by itself.
        session.isSignedIn = false
        session.sessionEndedBySelf = true
        #expect(await Self.eventually { toasts.toasts(in: window).first?.id == CloudSessionNotice.toastID },
                "an expired session signed out with no word")
        let toast = toasts.toasts(in: window).first
        #expect(toast?.message == CloudSessionStrings.expired)
        #expect(toast?.action?.title == CloudSessionStrings.signIn)
        #expect(toast?.duration == CmuxToast.untilClosed)

        #expect(toasts.runAction(id: CloudSessionNotice.toastID, in: window))
        #expect(session.signIns == 1, "Sign In did not open the sign-in")

        // Signing in again ends it.
        session.isSignedIn = true
        session.sessionEndedBySelf = false
        #expect(await Self.eventually { toasts.toasts(in: window).isEmpty })
    }

    @Test func closingTheExpiredNoticeForgetsWhyTheSessionEnded() {
        let window = makeWindow()
        defer { window.close() }
        let toasts = CmuxToastCenter(host: RecordingHost())
        let session = FakeSession()
        session.isSignedIn = false
        session.sessionEndedBySelf = true
        let notice = CloudSessionNotice(source: session, toasts: toasts, window: { window })
        defer { notice.stop() }
        notice.apply(CloudSessionNotice.shown(session))
        #expect(toasts.toasts(in: window).count == 1)

        #expect(toasts.close(id: CloudSessionNotice.toastID, in: window))

        #expect(session.dismissals == 1)
        #expect(CloudSessionNotice.shown(session) == .quiet)
    }

    @Test func thePersonsOwnSignOutShowsNothing() {
        let session = FakeSession()
        session.isSignedIn = false
        #expect(CloudSessionNotice.shown(session) == .quiet)
    }

    @Test func anOfflineLaunchStaysSignedInAndRetryChecksAgain() async {
        let window = makeWindow()
        defer { window.close() }
        let toasts = CmuxToastCenter(host: RecordingHost())
        let session = FakeSession()
        session.isSessionUnverified = true
        session.serverAnswers = false
        let notice = CloudSessionNotice(source: session, toasts: toasts, window: { window })
        defer { notice.stop() }
        notice.apply(CloudSessionNotice.shown(session))

        let toast = toasts.toasts(in: window).first
        #expect(toast?.message == CloudSessionStrings.unverified)
        #expect(toast?.action?.title == CloudSessionStrings.retry)
        #expect(session.isSignedIn, "an offline launch signed the person out")

        // Still offline: Retry checks, finds no answer, and the notice shows again.
        #expect(toasts.runAction(id: CloudSessionNotice.toastID, in: window))
        #expect(await Self.eventually { session.verifications == 1 && toasts.toasts(in: window).count == 1 },
                "a Retry that found no answer left no notice")

        // Back online: Retry verifies the session and the notice ends.
        session.serverAnswers = true
        #expect(toasts.runAction(id: CloudSessionNotice.toastID, in: window))
        #expect(await Self.eventually { session.verifications == 2 && toasts.toasts(in: window).isEmpty })
        #expect(session.isSessionUnverified == false)
    }

    @Test func aClosedOfflineNoticeStaysClosedUntilTheStateChanges() {
        let window = makeWindow()
        defer { window.close() }
        let toasts = CmuxToastCenter(host: RecordingHost())
        let session = FakeSession()
        session.isSessionUnverified = true
        let notice = CloudSessionNotice(source: session, toasts: toasts, window: { window })
        defer { notice.stop() }
        notice.apply(.unverified)
        #expect(toasts.close(id: CloudSessionNotice.toastID, in: window))

        notice.apply(.unverified)
        #expect(toasts.toasts(in: window).isEmpty, "a closed offline notice came back with nothing changed")

        notice.apply(.quiet)
        notice.apply(.unverified)
        #expect(toasts.toasts(in: window).count == 1)
    }
}

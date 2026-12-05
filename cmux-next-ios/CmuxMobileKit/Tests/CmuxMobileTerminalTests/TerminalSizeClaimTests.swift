import Foundation
import Testing
@testable import CmuxMobileTerminal

/// A page claims its size on the Mac only while it is on screen in the
/// foreground app with nothing over it (PROTOCOL.md, "Terminal size claims").
@Suite struct TerminalSizeClaimDebounceTests {
    typealias Debounce = TerminalSizeClaimDebounce<ContinuousClock.Instant>
    let t0 = ContinuousClock.now

    private func shown() -> Debounce {
        var claim = Debounce(delay: .seconds(1))
        claim.pageShown = true
        _ = claim.update(at: t0)
        return claim
    }

    @Test func leavingThePageReleasesAfterTheDelay() {
        var claim = shown()
        claim.pageShown = false
        let left = claim.update(at: t0)
        #expect(left.claims == nil, "released at once: a quick switch back would resize the Mac twice")
        #expect(left.recheck == t0.advanced(by: .seconds(1)))
        let later = claim.update(at: t0.advanced(by: .seconds(1)))
        #expect(later.claims == false)
        #expect(!claim.claims)
    }

    @Test func comingBackInsideTheDelayKeepsTheClaimWithoutAChange() {
        var claim = shown()
        claim.pageShown = false
        _ = claim.update(at: t0)
        claim.pageShown = true
        let back = claim.update(at: t0.advanced(by: .milliseconds(300)))
        #expect(back.claims == nil)
        #expect(back.recheck == nil)
        #expect(claim.claims)
        // The release that was due never goes out.
        #expect(claim.update(at: t0.advanced(by: .seconds(2))).claims == nil)
    }

    /// Leo, 2026-11-12: "if I do completely switch away, I want to be gone.
    /// I want to leave it." The background releases at once, no grace.
    @Test func theBackgroundReleasesAtOnce() {
        var claim = shown()
        claim.appActive = false
        let away = claim.update(at: t0)
        #expect(away.claims == false, "kept: the Mac's pane stays at the phone's size while the phone is away")
        #expect(away.recheck == nil)
        #expect(!claim.claims)
    }

    /// Background then foreground (an app switch, lock and unlock): released
    /// at once, claimed again at once, each sent exactly once.
    @Test func backgroundThenForegroundReleasesThenClaimsAtOnce() {
        var claim = shown()
        var sent: [Bool] = []
        for (step, active) in [(1, false), (40, true), (41, false), (42, true)] {
            claim.appActive = active
            if let change = claim.update(at: t0.advanced(by: .seconds(step))).claims { sent.append(change) }
        }
        #expect(sent == [false, true, false, true])
        #expect(claim.claims)
    }

    @Test func aBackgroundDuringAPendingReleaseReleasesAtOnce() {
        var claim = shown()
        claim.pageShown = false
        _ = claim.update(at: t0)
        claim.appActive = false
        #expect(claim.update(at: t0.advanced(by: .milliseconds(100))).claims == false)
    }

    @Test func aSheetOverThePageReleasesAndItsDismissalClaimsAgain() {
        var claim = shown()
        claim.covered = true
        _ = claim.update(at: t0)
        #expect(claim.update(at: t0.advanced(by: .seconds(1))).claims == false)
        claim.covered = false
        #expect(claim.update(at: t0.advanced(by: .seconds(5))).claims == true)
    }

    @Test func theForegroundClaimsAtOnceWhenThePageIsShown() {
        var claim = shown()
        claim.appActive = false
        _ = claim.update(at: t0)
        claim.appActive = true
        #expect(claim.update(at: t0.advanced(by: .milliseconds(1))).claims == true)
    }

    /// The app switcher, Control Center, Notification Center or a system
    /// alert over the app (it stays in the foreground): the person is not
    /// looking at the terminal. Released after the delay, like a sheet, so a
    /// glance at Control Center and back resizes nothing; active again claims
    /// at once (Aziz, 2026-12-05: every path where the terminal is no longer
    /// in front of the person gives the Mac its size back).
    @Test func theSystemsUIOverTheAppReleasesAfterTheDelayAndActiveClaimsAgain() {
        var claim = shown()
        claim.obscured = true
        let over = claim.update(at: t0)
        #expect(over.claims == nil)
        #expect(over.recheck == t0.advanced(by: .seconds(1)))
        #expect(claim.update(at: t0.advanced(by: .seconds(1))).claims == false)
        claim.obscured = false
        #expect(claim.update(at: t0.advanced(by: .seconds(3))).claims == true)
    }

    @Test func aGlanceAtControlCenterSendsNothing() {
        var claim = shown()
        claim.obscured = true
        _ = claim.update(at: t0)
        claim.obscured = false
        let back = claim.update(at: t0.advanced(by: .milliseconds(400)))
        #expect(back.claims == nil)
        #expect(claim.claims)
        #expect(claim.update(at: t0.advanced(by: .seconds(2))).claims == nil)
    }

    /// The app switcher then the background (a swipe up to another app):
    /// the background releases at once, not a second after the switcher.
    @Test func theBackgroundAfterTheAppSwitcherReleasesAtOnce() {
        var claim = shown()
        claim.obscured = true
        _ = claim.update(at: t0)
        claim.appActive = false
        #expect(claim.update(at: t0.advanced(by: .milliseconds(200))).claims == false)
    }

    /// Back in the foreground but still under the system's UI or the app
    /// lock (willEnterForeground comes before didBecomeActive, Face ID):
    /// nothing is claimed until the person can see the terminal.
    @Test func theForegroundUnderTheLockClaimsNothingUntilItGoes() {
        var claim = shown()
        claim.obscured = true
        claim.appActive = false
        #expect(claim.update(at: t0).claims == false)
        claim.appActive = true
        #expect(claim.update(at: t0.advanced(by: .seconds(1))).claims == nil)
        #expect(!claim.claims)
        claim.obscured = false
        #expect(claim.update(at: t0.advanced(by: .seconds(4))).claims == true)
    }

    /// A warm neighbour of the horizontal tabs, built beside the page the
    /// person opened: it never claimed the Mac's pane for the second its
    /// page was never shown (the Mac's pane narrowed for a tab nobody opened).
    @Test func aNeighbourNeverShownReleasesAtOnce() {
        var claim = Debounce(delay: .seconds(1))
        _ = claim.update(at: t0)
        claim.neighbour = true
        let beside = claim.update(at: t0.advanced(by: .milliseconds(5)))
        #expect(beside.claims == false)
        #expect(beside.recheck == nil)
        // Swiped to: it is the active page now, and claims.
        claim.neighbour = false
        claim.pageShown = true
        #expect(claim.update(at: t0.advanced(by: .seconds(3))).claims == true)
    }

    /// The page the person was on becomes a neighbour (a swipe to the next
    /// tab): the delay holds, so a quick swipe back resizes nothing.
    @Test func aPageShownThenANeighbourWaitsTheDelay() {
        var claim = shown()
        claim.pageShown = false
        claim.neighbour = true
        let left = claim.update(at: t0)
        #expect(left.claims == nil)
        #expect(left.recheck == t0.advanced(by: .seconds(1)))
        #expect(claim.update(at: t0.advanced(by: .seconds(1))).claims == false)
    }

    @Test func aPageNeverShownReleasesAfterTheDelay() {
        // A page laid out behind another (a neighbour in the pager) starts
        // claiming, like every session, and gives it up.
        var claim = Debounce(delay: .seconds(1))
        let first = claim.update(at: t0)
        #expect(first.claims == nil)
        #expect(claim.update(at: t0.advanced(by: .seconds(1))).claims == false)
    }
}

@MainActor @Suite struct TerminalSizeClaimerTests {
    @Test func theClaimerTellsTheSessionAfterTheDelay() async throws {
        var told: [Bool] = []
        let claimer = TerminalSizeClaimer(clock: ContinuousClock(), delay: .milliseconds(50)) { told.append($0) }
        claimer.set(pageShown: true)
        claimer.set(pageShown: false)
        #expect(told.isEmpty)
        for _ in 0..<100 where told.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(told == [false])
        claimer.set(pageShown: true)
        #expect(told == [false, true])
        // The background releases at once; the foreground claims at once.
        claimer.set(appActive: false)
        #expect(told == [false, true, false])
        claimer.set(appActive: true)
        #expect(told == [false, true, false, true])
    }

    @Test func aClaimerWhosePageNeverShowsReleases() async throws {
        var told: [Bool] = []
        let claimer = TerminalSizeClaimer(clock: ContinuousClock(), delay: .milliseconds(50)) { told.append($0) }
        for _ in 0..<100 where told.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(told == [false])
        _ = claimer
    }

    @Test func theClaimerReleasesUnderTheSystemsUIAndANeighbourAtOnce() async throws {
        var told: [Bool] = []
        let claimer = TerminalSizeClaimer(clock: ContinuousClock(), delay: .milliseconds(50)) { told.append($0) }
        claimer.set(pageShown: true)
        claimer.set(obscured: true)
        #expect(told.isEmpty)
        for _ in 0..<100 where told.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(told == [false])
        claimer.set(obscured: false)
        #expect(told == [false, true])

        var neighbourTold: [Bool] = []
        let neighbour = TerminalSizeClaimer(clock: ContinuousClock(), delay: .seconds(5)) { neighbourTold.append($0) }
        neighbour.set(neighbour: true)
        #expect(neighbourTold == [false], "a neighbour never shown kept its claim for the delay")
    }

    @Test func aQuickSwitchBackSendsNothing() async throws {
        var told: [Bool] = []
        let claimer = TerminalSizeClaimer(clock: ContinuousClock(), delay: .milliseconds(80)) { told.append($0) }
        claimer.set(pageShown: true)
        for _ in 0..<5 {
            claimer.set(pageShown: false)
            claimer.set(pageShown: true)
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(told.isEmpty)
    }
}


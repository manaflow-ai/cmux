import AppKit
@testable import CmuxNextTerminal
import CmuxNextWakeupsTestSupport
import Testing

/// Every new terminal view (a new tab, a split, a reopen, a workspace switch that makes its
/// terminals again) built a status label and showed it for "Starting…" with its opacity held
/// at 0 until the label's wait ended. Each unhide makes AppKit walk the window's views for cursor
/// rects: 12.5 ms of main thread a HEAVY workspace switch on cmux23 (STATUS 8158), for a label
/// that never appears when the attach answers within its wait (the usual case).
@MainActor @Suite struct TerminalStatusBannerLazyTests {
    static func banners(in view: NSView) -> [TerminalStatusBanner] {
        view.subviews.flatMap { sub in (sub as? TerminalStatusBanner).map { [$0] } ?? banners(in: sub) }
    }

    @Test func aFirstAttachBuildsNoLabel() {
        let host = TerminalHostView()
        host.showStatus(.connected)
        #expect(Self.banners(in: host).isEmpty, "a connected terminal has no label view")
        // A start that answers within its wait: nothing was built, nothing was shown.
        host.showStatus(.starting)
        host.showStatus(.connected)
        #expect(Self.banners(in: host).isEmpty, "a Starting… that clears within its wait builds no label")
        #expect(host.statusText == nil)
    }

    /// Automatic recovery says nothing in words (#44800; Leo: "pls no messages like this"): a reconnect builds
    /// no label at all, and a restore that lasts past its wait shows only the panes' one loading mark (#82645;
    /// Leo, 2026-12-13: "there are different loading spinners between terminal and agent gui, esp on restart to
    /// install"), its words only its accessibility label.
    @Test func automaticRecoveryNeverBuildsALabel() async throws {
        let clock = ManualClock()
        let host = TerminalHostView(clock: clock)
        let reconnecting = TerminalConnectionStatus.disconnected(.connectionLost, reconnecting: true)
        host.showStatus(reconnecting)
        clock.advance(by: .seconds(60))
        host.showStatus(reconnecting)
        #expect(host.statusText == nil)
        #expect(!host.statusLabelWaits)
        #expect(Self.banners(in: host).isEmpty)

        host.showStatus(.restoring)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(TerminalStatusBanner.restoringRevealDelay))
        var turns = 0
        while host.statusText == nil, turns < 10_000 { await Task.yield(); turns += 1 }
        let banner = try #require(Self.banners(in: host).first)
        #expect(banner.showsMark, "a lasting restore shows the loading mark, never words")
        #expect(banner.layer?.backgroundColor == nil, "no pill over the pane while it restores")
    }

    /// A start that lasts past its wait builds the label then and shows it; a lasting status
    /// builds it at once. Either way it is built once.
    @Test func aLastingStatusBuildsTheLabelOnce() async throws {
        let clock = ManualClock()
        let host = TerminalHostView(clock: clock)
        host.showStatus(.starting)
        #expect(Self.banners(in: host).isEmpty)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(TerminalStatusBanner.startingRevealDelay))
        var turns = 0
        while host.statusText == nil, turns < 10_000 { await Task.yield(); turns += 1 }
        #expect(host.statusText == "Starting…")
        #expect(Self.banners(in: host).count == 1)
        host.showStatus(.connected)
        #expect(host.statusText == nil)
        host.showStatus(.exited)
        #expect(host.statusText == "Process exited", "a lasting status shows at once")
        #expect(Self.banners(in: host).count == 1, "built once")
    }

    /// Review 2 of #33009: a status that comes after a wait's deadline, before the woken task ran,
    /// shows the label then; it does not start the wait again (another 0.5 s or 5 s).
    @Test func aStatusAfterTheDeadlineShowsTheLabelAtOnce() async throws {
        let clock = ManualClock()
        let host = TerminalHostView(clock: clock)
        host.showStatus(.starting)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(TerminalStatusBanner.startingRevealDelay))
        // No suspension since the advance: the woken task has not run on the main actor yet.
        host.showStatus(.starting)
        #expect(host.statusText == "Starting…", "the deadline passed: the label shows, the wait does not start again")
        #expect(!host.statusLabelWaits)
    }

    /// Leo, 2026-11-07: "the loading in-between indicator shouldn't all of a sudden become opaque ... we can just have
    /// the small symbols as loading indicators, like really transparent things." "Starting…" showed as a pill on the
    /// theme's raised surface over the pane. An in-between state has no surface of its own: no fill, no edge, its
    /// words only its accessibility label; a lasting status still reads as words on the pill.
    @Test func anInBetweenStateHasNoSurfaceOfItsOwn() async throws {
        let clock = ManualClock()
        let host = TerminalHostView(clock: clock)
        host.showStatus(.starting)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(TerminalStatusBanner.startingRevealDelay))
        var turns = 0
        while host.statusText == nil, turns < 10_000 { await Task.yield(); turns += 1 }
        #expect(host.statusText == "Starting…", "VoiceOver still reads the state")
        let banner = try #require(Self.banners(in: host).first)
        #expect(banner.layer?.backgroundColor == nil, "an opaque pill over the pane while it starts")
        #expect(banner.layer?.borderWidth == 0)
        #expect(banner.fittingSize.width < 40, "a small mark, not a label")
        host.showStatus(.exited)
        #expect(banner.layer?.backgroundColor != nil, "a lasting status reads as words on its pill")
    }
}

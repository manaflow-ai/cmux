import AppKit
@testable import CmuxNextTerminal
import CmuxNextWakeupsTestSupport
import Testing

/// A kept terminal that waits its turn in the app's restart is dead in the session's tree meanwhile, so
/// the session refuses its view's attach. After its quiet tries the view said "Disconnected: could not
/// attach · Still retrying" over the saved screen, while the app knew it was restoring that terminal.
/// While the app's restart of the tab is in flight a refused attach reads as restoring. Once that restart
/// ended, the view's next status is read as it is: a failed restart's dead look, or a real refusal.
@MainActor @Suite struct RestartInFlightReadsRestoringTests {
    private static let refused = TerminalConnectionStatus.disconnected(.attachFailed, reconnecting: false)
    private static let notice = "Disconnected: could not attach · Still retrying"

    /// Shows `statuses` in turn, each lasting past every reveal delay, and returns what the label said in each.
    private func said(_ host: TerminalHostView, _ clock: ManualClock, _ statuses: [TerminalConnectionStatus]) -> [String?] {
        statuses.map { status in
            host.showStatus(status)
            clock.advance(by: .seconds(60))
            host.showStatus(status) // past any deadline: a label that waited shows now
            return host.statusText
        }
    }

    @Test func aRefusedAttachSaysDisconnectedZeroTimesWhileTheRestartIsInFlight() {
        // What the view of a tab in line is told: restoring, then refused attaches past its quiet tries.
        let turns: [TerminalConnectionStatus] = [.restoring, Self.refused, Self.refused, .restoring, Self.refused]
        // The control: with no restart in flight the label says the notice at every refused attach.
        let plainClock = ManualClock(), plain = TerminalHostView(clock: plainClock)
        #expect(said(plain, plainClock, turns).filter { $0 == Self.notice }.count == 3, "SETUP: a refused attach says the notice")
        // In restart: the notice 0 times, and every turn says what a restoring view says.
        let clock = ManualClock(), host = TerminalHostView(clock: clock)
        host.showRestartInFlight(true)
        let words = said(host, clock, turns)
        #expect(words.filter { $0 == Self.notice }.count == 0)
        let restoringClock = ManualClock(), restoring = TerminalHostView(clock: restoringClock)
        #expect(words == said(restoring, restoringClock, turns.map { _ in .restoring }))
    }

    @Test func aRestartThatFailedLeavesTheDeadLook() {
        let clock = ManualClock(), host = TerminalHostView(clock: clock)
        host.showRestartInFlight(true)
        _ = said(host, clock, [.restoring, Self.refused])
        // The restart failed. The view's "exited" comes one hop later: no notice in between.
        host.showRestartInFlight(false)
        #expect(host.statusText != Self.notice, "the notice between the restart's end and the view's next status")
        host.showHostLoss(.restartFailed, cause: nil)
        #expect(host.statusText != Self.notice)
        host.showStatus(.exited)
        #expect(host.statusText == "Terminal stopped: it could not restart")
    }

    @Test func aRefusalAfterTheRestartLandedIsSaid() {
        let clock = ManualClock(), host = TerminalHostView(clock: clock)
        host.showRestartInFlight(true)
        _ = said(host, clock, [.restoring, Self.refused])
        // The restart landed; the view attaches again and that attach is refused past its quiet tries.
        host.showRestartInFlight(false)
        #expect(host.statusText != Self.notice)
        #expect(said(host, clock, [.restoring, Self.refused]).last == Self.notice, "a refusal after the restart is the true state")
    }
}

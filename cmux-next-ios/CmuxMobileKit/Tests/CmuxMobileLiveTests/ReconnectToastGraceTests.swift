import CmuxMobileDesign
import Foundation
import Testing
@testable import CmuxMobileLive

// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
/// Aziz, 2026-12-04: a Mac app restart links the phone again in 2-3 s (05:45:40Z to 05:45:42Z,
/// 05:49:42 to 05:49:45, 05:42:14 to 05:42:16), yet "Reconnecting…" showed each time. The
/// reconnect toast now waits ``LinkNoticeGrace/delay`` (3.5 s) of a down link: a link back within it
/// shows nothing, not even "Connected"; one down longer shows "Reconnecting…" until it is back. A
/// hard failure (the Mac offline) shows at once.
///
/// Time moves only when the test moves the ``LinkTestClock``; the redial waits until the test lets
/// it through (``ClosingDaemonDialer/holdsDials``), as a Mac that is restarting does.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct ReconnectToastGraceTests {
    let channel = WorkspacesChannelLostTests()

    /// The link to the Mac drops; its redial is held until ``ClosingDaemonDialer/releaseDials()``.
    private func drop(_ rig: WorkspacesChannelLostTests.Rig) async throws {
        try #require(rig.live.focused === rig.session, "the Mac is the focused one")
        rig.dialer.holdsDials = true
        let link = rig.session.link
        link.send(.linkDropped(generation: link.dialGeneration, reason: "the Mac app quit"))
        try await channel.eventually("the redial") {
            if case .connecting = link.phase { return rig.session.linkDownSince != nil }
            return false
        }
    }

    /// The banner the grace sleeps for: due `LinkNoticeGrace.delay` after the drop.
    private func graceArmed(_ rig: WorkspacesChannelLostTests.Rig, droppedAt: LinkTestClock.Instant) async throws {
        let due = droppedAt.advanced(by: LinkNoticeGrace.delay)
        try await channel.eventually("the toast's grace to wait until \(LinkNoticeGrace.delay) after the drop") {
            rig.clock.isSleeping(until: due)
        }
    }

    @Test func aTwoSecondDropShowsNoToast() async throws {
        let rig = try await channel.rig()
        defer { rig.stop() }
        try await channel.eventually("the first link's banner to settle") { rig.live.banner == nil }
        let droppedAt = rig.clock.now
        try await drop(rig)
        try await graceArmed(rig, droppedAt: droppedAt)
        #expect(rig.live.banner == nil, "no toast the moment the link drops")

        // Two seconds later the Mac app is back and the redial links.
        rig.clock.advance(by: .seconds(2))
        try await channel.letWokenTasksRun()
        #expect(rig.live.banner == nil, "no toast two seconds in")
        rig.dialer.releaseDials()
        try await channel.eventually("the link back") { rig.session.link.phase.isConnected }
        try await channel.letWokenTasksRun()
        #expect(rig.live.banner == nil, "no \"Connected\" flash for a toast that never showed")

        // Nothing comes later either: the grace's wait ended with the link's return.
        rig.clock.advance(by: .seconds(4))
        try await channel.letWokenTasksRun()
        #expect(rig.live.banner == nil)
    }

    @Test func aSixSecondDropShowsTheToastAndHidesItOnceBack() async throws {
        let rig = try await channel.rig()
        defer { rig.stop() }
        try await channel.eventually("the first link's banner to settle") { rig.live.banner == nil }
        let droppedAt = rig.clock.now
        try await drop(rig)
        try await graceArmed(rig, droppedAt: droppedAt)
        #expect(rig.live.banner == nil)

        // Just before the grace ends: still nothing.
        rig.clock.advance(by: LinkNoticeGrace.delay - .milliseconds(100))
        try await channel.letWokenTasksRun()
        #expect(rig.live.banner == nil, "nothing inside the grace")

        // The grace ends with the link still down: "Reconnecting…".
        rig.clock.advance(by: .milliseconds(100))
        try await channel.eventually("the reconnect toast") { rig.live.banner != nil }
        #expect(rig.live.banner?.text == "Reconnecting…")
        #expect(rig.live.banner?.identity == channel.macID, "the toast's Retry is this Mac's")

        // Six seconds in, the Mac is back: "Connected" for a moment (1.5 s), then nothing.
        rig.clock.advance(by: .seconds(6) - LinkNoticeGrace.delay)
        try await channel.letWokenTasksRun()
        #expect(rig.live.banner?.text == "Reconnecting…", "still down at six seconds")
        rig.dialer.releaseDials()
        try await channel.eventually("the link back") { rig.session.link.phase.isConnected }
        try await channel.eventually("the reconnect toast replaced") { rig.live.banner?.text != "Reconnecting…" }
        if rig.live.banner == .connected {
            let gone = rig.clock.now.advanced(by: .milliseconds(1500))
            try await channel.eventually("the Connected toast's timer") { rig.clock.isSleeping(until: gone) || rig.live.banner == nil }
            rig.clock.advance(by: .milliseconds(1500))
        }
        try await channel.eventually("the toast hidden once the link is back") { rig.live.banner == nil }
    }

    /// A hard failure does not wait: the Mac going offline says so at once.
    @Test func anOfflineMacShowsAtOnce() async throws {
        let rig = try await channel.rig()
        defer { rig.stop() }
        try await channel.eventually("the first link's banner to settle") { rig.live.banner == nil }
        let link = rig.session.link
        let target = try #require(link.target)
        link.send(.target(LinkMachine.Target(macID: target.macID, name: target.name, isOnline: false)))
        link.send(.linkDropped(generation: link.dialGeneration, reason: "the Mac went offline"))
        try await channel.eventually("the offline toast, with no clock moved") { rig.live.banner?.text == "Offline" }
        #expect(rig.live.banner?.offersRetry == true)
    }

    /// The pure rule: how long a reconnect's toast still waits after the link was down a while.
    @Test func theGraceIsAboutThreeAndAHalfSeconds() {
        #expect(LinkNoticeGrace.delay >= .seconds(3) && LinkNoticeGrace.delay <= .seconds(4))
        #expect(LinkNoticeGrace.remaining(downFor: .zero) == LinkNoticeGrace.delay)
        #expect(LinkNoticeGrace.remaining(downFor: .seconds(2)) == LinkNoticeGrace.delay - .seconds(2))
        #expect(LinkNoticeGrace.remaining(downFor: .seconds(6)) == .zero)
        #expect(ConnectionBannerState.reconnecting(to: "Mac").waitsOutGrace)
        #expect(ConnectionBannerState.connecting(to: "Mac").waitsOutGrace)
        #expect(!ConnectionBannerState.macOffline("Mac").waitsOutGrace, "an offline Mac never waits")
        #expect(!ConnectionBannerState.signedOut.waitsOutGrace)
        #expect(!ConnectionBannerState.connectionFailed.waitsOutGrace)
    }
}
#endif

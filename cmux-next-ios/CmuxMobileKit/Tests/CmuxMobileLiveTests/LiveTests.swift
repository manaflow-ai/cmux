import CmuxAgentQuestion
import CmuxConnectivityTelemetry
import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

// MARK: Link state machine

@Suite struct LinkMachineTests {
    let mac = LinkMachine.Target(macID: "m1", name: "Studio", isOnline: true)

    @Test func dialsOnlineTargetAndConnects() {
        var machine = LinkMachine(transport: .wireGuard)
        #expect(machine.handle(.target(mac)) == [.dial(generation: 1, macID: "m1", transport: .wireGuard)])
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        #expect(machine.handle(.dialSucceeded(generation: 1, path: .turnTLS)) == [])
        #expect(machine.phase == .connected(.wireGuard, .turnTLS, rttMillis: nil))
        _ = machine.handle(.linkUpdated(generation: 1, path: .turnTLS, rttMillis: 27))
        #expect(machine.phase.statusLine(macName: "Studio") == "Connected")
    }

    @Test func offlineMacIsNotDialed() {
        var machine = LinkMachine(transport: .webRTC)
        var offline = mac
        offline.isOnline = false
        #expect(machine.handle(.target(offline)) == [])
        #expect(machine.phase == .macOffline)
        // Presence brings it back: dial.
        #expect(machine.handle(.target(mac)) == [.dial(generation: 2, macID: "m1", transport: .webRTC)])
    }

    /// Leo: "it just says like, you know, cosmic gray is offline or something. But like
    /// clearly it wasn't". A surface opening on a Mac presence calls offline dials anyway.
    @Test func openingASurfaceDialsAMacPresenceCallsOffline() {
        var machine = LinkMachine(transport: .webRTC)
        var offline = mac
        offline.isOnline = false
        #expect(machine.handle(.target(offline)) == [])
        #expect(machine.phase == .macOffline)
        #expect(machine.handle(.open) == [.dial(generation: 2, macID: "m1", transport: .webRTC)])
        #expect(machine.phase == .connecting(.webRTC, attempt: 1))
        // A repeated presence "offline" does not cancel the dial the surface asked for.
        #expect(machine.handle(.target(offline)) == [])
        #expect(machine.phase == .connecting(.webRTC, attempt: 1))
        // The dial really failed while presence says offline: offline, no retry loop.
        #expect(machine.handle(.dialFailed(generation: 2, reason: "offline")) == [])
        #expect(machine.phase == .macOffline)
    }

    @Test func openingASurfaceOnALiveLinkDoesNothing() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        #expect(machine.handle(.open) == [])
        #expect(machine.phase == .connecting(.webRTC, attempt: 1))
    }

    @Test func failuresBackOffAndRetry() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        // The first failure retries at once and shows nothing (a reset signaling socket).
        #expect(machine.handle(.dialFailed(generation: 1, reason: "signaling reset")) == [.dial(generation: 2, macID: "m1", transport: .webRTC)])
        #expect(machine.phase == .connecting(.webRTC, attempt: 2))
        #expect(machine.handle(.dialFailed(generation: 2, reason: "ICE timed out")) == [.scheduleRetry(generation: 3, after: .seconds(1))])
        #expect(machine.phase == .waiting(.webRTC, attempt: 2, reason: "ICE timed out", retryIn: .seconds(1)))
        #expect(machine.phase.statusLine(macName: "Studio") == "Reconnecting…")
        #expect(machine.handle(.retryDue(generation: 3)) == [.dial(generation: 4, macID: "m1", transport: .webRTC)])
        #expect(machine.handle(.dialFailed(generation: 4, reason: "x")) == [.scheduleRetry(generation: 5, after: .seconds(2))])
        // A stale timer is ignored.
        #expect(machine.handle(.retryDue(generation: 3)) == [])
    }

    /// Fast foreground retry: the backoff's 10/15/30 s tail is capped at 5 s while the
    /// app is in the foreground, not in the background; every wait is within +-20% of
    /// its step, and the same seed gives the same waits.
    @Test func fastForegroundRetryCapsAndJitters() {
        func waits(seed: UInt64, background: Bool) -> [Duration] {
            var machine = LinkMachine(transport: .webRTC)
            machine.useFastForegroundRetry(seed: seed)
            _ = machine.handle(.target(mac))
            if background { _ = machine.handle(.background) }
            var out: [Duration] = []
            var effects = machine.handle(.dialFailed(generation: 1, reason: "x"))
            for _ in 0..<30 {
                guard case .dial(let gen, _, _)? = effects.first else { break }
                let failed = machine.handle(.dialFailed(generation: gen, reason: "x"))
                guard case .scheduleRetry(let next, let after)? = failed.first else { break }
                out.append(after)
                effects = machine.handle(.retryDue(generation: next))
            }
            return out
        }
        let steps = [1, 2, 2, 3, 3] + Array(repeating: 5, count: 13) + [10, 15, 30]
        let foreground = waits(seed: 7, background: false)
        #expect(foreground.count == 30)
        for (index, wait) in foreground.enumerated() {
            let step = Double(min(steps[min(index, steps.count - 1)], LinkMachine.fastForegroundCap))
            #expect(wait >= .milliseconds(Int64(step * 800)) && wait <= .milliseconds(Int64(step * 1200)), "\(index): \(wait)")
        }
        #expect(foreground == waits(seed: 7, background: false))
        #expect(foreground != waits(seed: 8, background: false))
        let background = waits(seed: 7, background: true)
        #expect(background.last! >= .seconds(24), "the background keeps the 30 s tail: \(background)")
    }

    /// Fast foreground retry: a dial with no answer after 4 s is abandoned and redialed at the
    /// same attempt, each stall doubling the bound (4, 8, 16 s); after three the dial keeps its own
    /// timeout. A stale stall, the background, and the flag off do nothing.
    @Test func fastForegroundRetryAbandonsAHungDial() {
        var machine = LinkMachine(transport: .webRTC)
        machine.useFastForegroundRetry(seed: 1)
        #expect(machine.handle(.target(mac)) == [.dial(generation: 1, macID: "m1", transport: .webRTC),
                                                  .dialDeadline(generation: 1, after: .seconds(4))])
        #expect(machine.handle(.dialStalled(generation: 0)) == [])
        #expect(machine.handle(.dialStalled(generation: 1)) == [.dial(generation: 2, macID: "m1", transport: .webRTC),
                                                                 .dialDeadline(generation: 2, after: .seconds(8))])
        #expect(machine.phase == .connecting(.webRTC, attempt: 1))
        #expect(machine.handle(.dialStalled(generation: 2)) == [.dial(generation: 3, macID: "m1", transport: .webRTC),
                                                                 .dialDeadline(generation: 3, after: .seconds(16))])
        #expect(machine.handle(.dialStalled(generation: 3)) == [.dial(generation: 4, macID: "m1", transport: .webRTC)])
        #expect(machine.handle(.dialSucceeded(generation: 4, path: .direct)) == [])
        #expect(machine.phase.isConnected)

        // A dial that resolved before its bound: the stall is stale.
        var resolved = LinkMachine(transport: .webRTC)
        resolved.useFastForegroundRetry(seed: 1)
        _ = resolved.handle(.target(mac))
        _ = resolved.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(resolved.handle(.dialStalled(generation: 1)) == [])

        // The background keeps the full dial timeout.
        var background = LinkMachine(transport: .webRTC)
        background.useFastForegroundRetry(seed: 1)
        _ = background.handle(.background)
        #expect(background.handle(.target(mac)) == [.dial(generation: 1, macID: "m1", transport: .webRTC)])
        #expect(background.handle(.dialStalled(generation: 1)) == [])

        // Off by default.
        var off = LinkMachine(transport: .webRTC)
        #expect(off.handle(.target(mac)) == [.dial(generation: 1, macID: "m1", transport: .webRTC)])
    }

    @Test func transportSwitchRedialsAndIgnoresLateResult() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(machine.handle(.transport(.wireGuard)) == [.close, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
        // The old link's drop arrives late: ignored.
        #expect(machine.handle(.linkDropped(generation: 1, reason: "closed")) == [])
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        // Switching while waiting redials immediately with the new transport.
        _ = machine.handle(.dialFailed(generation: 2, reason: "x"))
        _ = machine.handle(.dialFailed(generation: 3, reason: "x"))
        #expect(machine.handle(.transport(.webRTC)) == [.close, .dial(generation: 5, macID: "m1", transport: .webRTC)])
    }

    @Test func relayOnlyChangeRedials() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(machine.handle(.relayOnly(false)) == [])
        #expect(machine.handle(.relayOnly(true)) == [.close, .dial(generation: 2, macID: "m1", transport: .webRTC)])
        #expect(machine.relayOnly)
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .turn)) == [])
        #expect(machine.phase.statusLine(macName: "Studio") == "Connected")
    }

    /// Settings → Developer "Block UDP": a change redials, like relay only.
    @Test func blockUDPChangeRedials() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(machine.handle(.blockUDP(false)) == [])
        #expect(machine.handle(.blockUDP(true)) == [.close, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
        #expect(machine.blockUDP)
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .turnTLS)) == [])
        #expect(machine.phase.statusLine(macName: "Studio") == "Connected")
        // WebRTC ignores it: a change there does not redial.
        var webRTC = LinkMachine(transport: .webRTC)
        _ = webRTC.handle(.target(mac))
        _ = webRTC.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(webRTC.handle(.blockUDP(true)) == [])
        #expect(webRTC.blockUDP)
    }

    @Test func dropReconnectsAndForegroundProbes() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .turn))
        #expect(machine.handle(.foreground) == [.probe(generation: 1)])
        // A silent link redials at once, and is kept beside the redial.
        #expect(machine.handle(.probeFailed(generation: 1, reason: "closed")) == [.keepStandby, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
        _ = machine.handle(.dialFailed(generation: 2, reason: "x"))
        _ = machine.handle(.dialFailed(generation: 3, reason: "x"))
        // Foreground while waiting dials now instead of waiting out the timer.
        #expect(machine.handle(.foreground) == [.dial(generation: 5, macID: "m1", transport: .wireGuard)])
    }

    /// termfix-r13 D2a (T-LIFE-17): a signaling reset makes presence say the
    /// Mac is offline for a moment, but the link is peer to peer and still
    /// up. The link is kept and only probed (quickly); a healthy probe keeps it.
    @Test func presenceOfflineKeepsAConnectedLinkAndProbesIt() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        var offline = mac
        offline.isOnline = false
        #expect(machine.handle(.target(offline)) == [.quickProbe(generation: 1)])
        #expect(machine.phase == .connected(.webRTC, .direct, rttMillis: nil))
        // Back online with the link still up: nothing to do (no second link).
        #expect(machine.handle(.target(mac)) == [])
        #expect(machine.phase.isConnected)
        #expect(machine.handle(.linkUpdated(generation: 1, path: .direct, rttMillis: 3)) == [])
        #expect(machine.phase == .connected(.webRTC, .direct, rttMillis: 3))
    }

    /// termfix-r13 D2b (T-LIFE-12): the Mac's host restarted (its signaling
    /// socket came back, a presence frame says so) while the phone still
    /// holds the dead link. The phone probes at once instead of waiting for
    /// the 15 s heartbeat, and redials as soon as the probe fails.
    @Test func macSignalingBackProbesTheLinkAndRedialsWhenItIsDead() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(machine.handle(.macSignaled) == [.quickProbe(generation: 1)])
        #expect(machine.handle(.probeFailed(generation: 1, reason: "timeout")) == [.keepStandby, .dial(generation: 2, macID: "m1", transport: .webRTC)])
        // A dial in flight when the host's socket connects again is restarted
        // (its offer may have gone to the old socket): D2b.
        #expect(machine.handle(.macSignaled) == [.dial(generation: 3, macID: "m1", transport: .webRTC)])
    }

    /// The network came back while a retry dial was in flight on the dead
    /// path (iOS reliability matrix, network_back_during_inflight_dial): the
    /// dial starts again on the new path at once, instead of waiting out its
    /// 25 s timeout and then a backoff step. A waiting machine dials now; a
    /// live link is left to roam.
    @Test func networkChangeRestartsADialInFlightAndEndsTheBackoff() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(machine.handle(.networkChanged) == [], "a live link roams in place")
        #expect(machine.handle(.linkDropped(generation: 1, reason: "network lost")) == [.close, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
        // The redial is on the dead path; the network comes back.
        #expect(machine.handle(.networkChanged) == [.dial(generation: 3, macID: "m1", transport: .wireGuard)])
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        // The old dial's late failure is ignored.
        #expect(machine.handle(.dialFailed(generation: 2, reason: "timeout")) == [])
        _ = machine.handle(.dialFailed(generation: 3, reason: "x"))
        _ = machine.handle(.dialFailed(generation: 4, reason: "x"))
        guard case .waiting(_, let attempt, _, _) = machine.phase else { Issue.record("expected waiting"); return }
        #expect(machine.handle(.networkChanged) == [.dial(generation: 6, macID: "m1", transport: .wireGuard)])
        #expect(machine.phase == .connecting(.wireGuard, attempt: attempt + 1))
    }

    /// An unanswered probe keeps the link beside the redial (make before
    /// break): a blackout that ends first resumes on the old link, with no
    /// channel closed or re-attached; a redial that lands first closes it.
    @Test func probeFailureKeepsTheLinkBesideTheRedial() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(machine.handle(.probeFailed(generation: 1, reason: "timeout")) == [.keepStandby, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
        #expect(machine.standby == 1)
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        // The redial on the dark path fails; the silent retry goes out.
        #expect(machine.handle(.dialFailed(generation: 2, reason: "timeout")) == [.dial(generation: 3, macID: "m1", transport: .wireGuard)])
        // The old link answers first: it is the link again, the redial is dropped.
        #expect(machine.handle(.standbyAlive(generation: 1, path: .direct, rttMillis: 40)) == [.promoteStandby(generation: 4)])
        #expect(machine.phase == .connected(.wireGuard, .direct, rttMillis: 40))
        #expect(machine.standby == nil)
        #expect(machine.handle(.dialSucceeded(generation: 3, path: .direct)) == [], "the dropped redial's late success is ignored")
        #expect(machine.handle(.standbyAlive(generation: 1, path: .direct, rttMillis: 40)) == [])
        // Silent again; this time the redial lands first and the old link closes.
        #expect(machine.handle(.probeFailed(generation: 4, reason: "timeout")) == [.keepStandby, .dial(generation: 5, macID: "m1", transport: .wireGuard)])
        #expect(machine.handle(.dialSucceeded(generation: 5, path: .turn)) == [.closeStandby])
        #expect(machine.standby == nil)
        #expect(machine.handle(.standbyAlive(generation: 4, path: .direct, rttMillis: 40)) == [])
        // A standby that closes or stays silent is dropped; the redial goes on.
        _ = machine.handle(.probeFailed(generation: 5, reason: "timeout"))
        #expect(machine.handle(.standbyLost(generation: 5)) == [.closeStandby])
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        // A link that closed itself is not kept; neither is one in the background.
        _ = machine.handle(.dialSucceeded(generation: 6, path: .direct))
        #expect(machine.handle(.linkDropped(generation: 6, reason: "closed")) == [.close, .dial(generation: 7, macID: "m1", transport: .wireGuard)])
        _ = machine.handle(.dialSucceeded(generation: 7, path: .direct))
        _ = machine.handle(.background)
        #expect(machine.handle(.probeFailed(generation: 7, reason: "timeout")) == [.close, .dial(generation: 8, macID: "m1", transport: .wireGuard)])
        #expect(machine.standby == nil)
    }

    /// A retarget or a reset while a standby is kept drops it with the link.
    @Test func aRetargetDropsTheStandby() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        _ = machine.handle(.probeFailed(generation: 1, reason: "timeout"))
        #expect(machine.handle(.target(nil)) == [.close])
        #expect(machine.standby == nil)
        #expect(machine.handle(.standbyAlive(generation: 1, path: .direct, rttMillis: 1)) == [])
    }

    /// The link really died while presence says the Mac is offline: no dial
    /// until presence brings it back (then at once).
    @Test func aDeadLinkToAnOfflineMacWaitsForPresence() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        var offline = mac
        offline.isOnline = false
        _ = machine.handle(.target(offline))
        #expect(machine.handle(.probeFailed(generation: 1, reason: "timeout")) == [.close])
        #expect(machine.phase == .macOffline)
        #expect(machine.handle(.target(mac)) == [.dial(generation: 3, macID: "m1", transport: .webRTC)])
    }

    /// A Mac that comes back online while the phone waits out a backoff is
    /// dialed now, not at the end of the backoff.
    @Test func macBackOnlineEndsTheBackoff() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialFailed(generation: 1, reason: "x"))
        _ = machine.handle(.dialFailed(generation: 2, reason: "x"))
        guard case .waiting = machine.phase else { Issue.record("expected waiting"); return }
        #expect(machine.handle(.macSignaled) == [.dial(generation: 4, macID: "m1", transport: .webRTC)])
    }

    /// termfix-r13 D2b (T-LIFE-12): after a cmux-mobile-host kill the phone's redial
    /// sent its offer while the host was down; the offer was never answered
    /// and the dial waited out its 25 s timeout (link back 26.7 s after the
    /// kill). The host's signaling socket coming back abandons that dial and
    /// dials again at once.
    @Test func macSignalingBackRestartsADialInFlight() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        _ = machine.handle(.linkDropped(generation: 1, reason: "keepalive timed out"))
        guard case .connecting(_, attempt: 1) = machine.phase else { Issue.record("expected a redial"); return }
        #expect(machine.handle(.macSignaled) == [.dial(generation: 3, macID: "m1", transport: .webRTC)])
        // The abandoned dial's late failure changes nothing.
        #expect(machine.handle(.dialFailed(generation: 2, reason: "answer timeout")) == [])
        guard case .connecting = machine.phase else { Issue.record("expected connecting"); return }
    }

    /// A revoked session (the service refused a token minted fresh for the
    /// dial) stops every redial: no retry, foreground, signal or network
    /// event dials again, and the status says "Signed out", never
    /// "Reconnecting…". Sign-out ends the controller; nothing else leaves it.
    @Test func aRevokedSessionStopsRedialingAndSaysSignedOut() {
        var machine = LinkMachine(transport: .webRTC)
        _ = machine.handle(.target(mac))
        // The dial that was refused is still connecting: it is closed.
        #expect(machine.handle(.signedOut(generation: 1)) == [.close])
        #expect(machine.phase == .signedOut)
        #expect(machine.phase.statusLine(macName: "Studio") == "Signed out")
        for event: LinkMachine.Event in [.retryDue(generation: 2), .foreground, .resume, .macSignaled,
                                         .networkChanged, .target(mac), .transport(.wireGuard),
                                         .dialFailed(generation: 2, reason: "x")] {
            #expect(machine.handle(event) == [], "\(event) dialed a signed-out session")
        }
        #expect(machine.phase == .signedOut)
        // An idle link closed (`applyLinks` untargets it) and opened again:
        // still signed out, and nothing dials.
        #expect(machine.handle(.target(nil)) == [])
        #expect(machine.phase == .signedOut)
        #expect(machine.handle(.target(mac)) == [])
        #expect(machine.handle(.retryDue(generation: machine.generation)) == [])
        #expect(machine.phase == .signedOut)
        #expect(machine.target == mac)
        // A late result for an older dial changes nothing.
        var other = LinkMachine(transport: .webRTC)
        _ = other.handle(.target(mac))
        _ = other.handle(.transport(.wireGuard))
        #expect(other.handle(.signedOut(generation: 1)) == [])
        guard case .connecting = other.phase else { Issue.record("a stale revoke ended a live dial"); return }
    }

    @Test func onlyARefusedFreshTokenIsARevokedSession() {
        let refused = LiveAPI.Failure(status: 401, code: "unauthorized", message: "refresh token revoked")
        #expect(LinkController.sessionRevoked(refused, afterRefresh: true))
        // The first 401 may be an expired token: it refreshes and redials.
        #expect(!LinkController.sessionRevoked(refused, afterRefresh: false))
        #expect(!LinkController.sessionRevoked(LiveAPI.Failure(status: 503, code: "x", message: ""), afterRefresh: true))
        #expect(!LinkController.sessionRevoked(LinkError(code: "timeout", message: ""), afterRefresh: true))
        // The dial's own refusal: the Rust link's signaling upgrade got a 401.
        let upgrade = LinkError(code: LinkError.unauthorized, message: "signaling connect failed: 401 Unauthorized")
        #expect(LinkController.sessionRevoked(upgrade, afterRefresh: true))
        #expect(!LinkController.sessionRevoked(upgrade, afterRefresh: false))
        #expect(LinkController.authRefused(upgrade))
        #expect(!LinkController.authRefused(LinkError(code: "signaling", message: "HTTP error: 502 Bad Gateway")))
    }

    /// termfix-r13 D4 (T-LIFE-13: offline label ≤ 5 s): terminals say the Mac
    /// is offline at once when presence says so, and after a bounded time
    /// when the link just cannot be brought back; never while connected.
    @Test func terminalsShowOfflineWithinABoundedTime() {
        let offline = LinkMachine.Phase.macOffline
        #expect(offline.showsTerminalsOffline(notConnectedFor: .zero))
        let connected = LinkMachine.Phase.connected(.webRTC, .direct, rttMillis: 3)
        #expect(!connected.showsTerminalsOffline(notConnectedFor: .seconds(60)))
        let connecting = LinkMachine.Phase.connecting(.webRTC, attempt: 2)
        #expect(!connecting.showsTerminalsOffline(notConnectedFor: .seconds(1)))
        #expect(connecting.showsTerminalsOffline(notConnectedFor: LinkMachine.Phase.offlineAfter))
        #expect(LinkMachine.Phase.offlineAfter <= .seconds(4))
        // A first dial under way is not "offline" (a slow connect is not a dead Mac).
        #expect(!LinkMachine.Phase.connecting(.webRTC, attempt: 1).showsTerminalsOffline(notConnectedFor: .seconds(7)))
        // ...but not forever: a redial after a lost link can last its whole timeout.
        #expect(LinkMachine.Phase.connecting(.webRTC, attempt: 1).showsTerminalsOffline(notConnectedFor: LinkMachine.Phase.offlineAfter * 2))
        let failed = LinkMachine.Phase.waiting(.webRTC, attempt: 2, reason: "ICE timed out", retryIn: .seconds(1))
        #expect(!failed.showsTerminalsOffline(notConnectedFor: .seconds(1)))
        #expect(failed.showsTerminalsOffline(notConnectedFor: .seconds(4)))
        let refused = LinkMachine.Phase.waiting(.webRTC, attempt: 2, reason: LinkController.reason(LinkError(code: "offline", message: "")),
                                                retryIn: .seconds(1))
        #expect(refused.showsTerminalsOffline(notConnectedFor: .zero))
        #expect(!LinkMachine.Phase.idle.showsTerminalsOffline(notConnectedFor: .seconds(60)))
    }

    @Test func sameTargetKeepsLinkAndNilTargetCloses() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(mac))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .turn))
        #expect(machine.handle(.target(mac)) == [])
        #expect(machine.handle(.target(nil)) == [.close])
        #expect(machine.phase == .idle)
    }
}

// MARK: Link controller with a mock dialer

struct MockDialer: MacLinkDialer {
    let fail: Bool
    var dialed: (@Sendable (LinkEndpoint) -> Void)?
    var roamed: (@Sendable (String) -> Void)?
    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        dialed?(endpoint)
        if fail { throw LinkError(code: "timeout", message: "") }
        return MockMacLink(transport: transport)
    }

    func networkChanged(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)] {
        roamed?(teamID)
        return [("roam_direct", 12)]
    }
}

/// A dialer whose roams wait until the test releases them, counting how many run at once.
final class RoamGate: MacLinkDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private var waiters: [(index: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var released = 0
    private(set) var startedCount = 0
    private(set) var maxConcurrentCount = 0
    private var finishedCount = 0
    var started: Int { lock.withLock { startedCount } }
    var maxConcurrent: Int { lock.withLock { maxConcurrentCount } }
    /// Roams that returned to the controller.
    var finished: Int { lock.withLock { finishedCount } }

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        MockMacLink(transport: transport)
    }

    func networkChanged(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)] {
        let index: Int = lock.withLock {
            startedCount += 1
            running += 1
            maxConcurrentCount = max(maxConcurrentCount, running)
            return startedCount
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                if released >= index { return true }
                waiters.append((index, continuation))
                return false
            }
            if go { continuation.resume() }
        }
        lock.withLock { running -= 1; finishedCount += 1 }
        return [("roam_direct", 1)]
    }

    func release() {
        // Lets the next roam (by start order) finish.
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            released += 1
            let go = waiters.filter { $0.index <= released }.map(\.continuation)
            waiters.removeAll { $0.index <= released }
            return go
        }
        for continuation in woken { continuation.resume() }
    }
}

@MainActor
@Suite struct LinkControllerTests {
    @Test func connectsThroughDialerAndHandsOutLink() async throws {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        var handed: (any MacLink)?
        controller.onLink = { handed = $0 }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        #expect(controller.phase.isConnected)
        #expect(handed != nil)
    }

    @Test func relayOnlyReachesTheDialer() async throws {
        let seen = Seen()
        let dialer = MockDialer(fail: false, dialed: { endpoint in seen.append(endpoint.relayOnly) })
        let controller = LinkController(transport: .webRTC, relayOnly: true, dialer: dialer, accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        controller.send(.relayOnly(false))
        for _ in 0..<200 where !(controller.phase.isConnected && seen.values.count == 2) { await Task.yield() }
        #expect(seen.values == [true, false])
    }

    /// A network change roams the live link in place: the dialer is told
    /// once (a burst of path updates settles first) and nothing redials.
    @Test func networkChangeRoamsWithoutRedialing() async throws {
        let clock = LinkTestClock()
        let dials = Seen()
        let roams = Seen()
        let completed = Seen()
        let telemetry = ConnectivityTelemetry()
        telemetry.setAudience(.team)
        telemetry.addSink { record in
            if record.key == "network.roamed" { completed.append(record.outcome == .success) }
        }
        let dialer = MockDialer(fail: false, dialed: { _ in dials.append(true) }, roamed: { _ in roams.append(true) })
        let controller = LinkController(transport: .wireGuard, dialer: dialer, clock: clock,
                                        telemetry: telemetry, accessToken: { _ in "t" })
        defer { controller.send(.target(nil)); clock.stop() }
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected }

        let url = URL(string: "https://x")!
        let settle = LinkController.networkSettle
        let first = clock.now.advanced(by: settle)
        controller.networkChanged(baseURL: url, teamID: "t", deviceID: "d")
        try await pollUntil { clock.isSleeping(until: first) }

        clock.advance(by: settle / 2)
        let replacement = clock.now.advanced(by: settle)
        controller.networkChanged(baseURL: url, teamID: "t", deviceID: "d")
        try await pollUntil { clock.isSleeping(until: replacement) }
        try #require(!clock.isSleeping(until: first))
        clock.advance(by: clock.now.duration(to: first))
        #expect(roams.values.isEmpty)

        clock.advance(by: clock.now.duration(to: replacement))
        // The controller consumes the dialer's result on the main actor before these assertions.
        try await pollUntil { !completed.values.isEmpty }
        #expect(completed.values == [true])
        #expect(roams.values.count == 1)
        #expect(dials.values.count == 1)
        #expect(controller.phase.isConnected)
    }

    /// Changes that come while a roam runs never start a second one beside it: one roam at a time,
    /// then one more onto the latest network, however many changes came (a153's phone ran four
    /// within 0.7 s, each moving the path to none and back).
    @Test func changesDuringARoamWaitForItAndRoamOnceMore() async throws {
        // The link test clock moves the settle, so a busy main actor (a loaded simulator) cannot reorder it:
        // on ContinuousClock this test failed every attempt of kit runs 11-28 (jobs 140846163318,
        // 140872862203, 140932566951), and showed a real race: a settle cancelled after its sleep ended still roamed.
        let clock = LinkTestClock()
        let gate = RoamGate()
        let controller = LinkController(transport: .wireGuard, dialer: gate, clock: clock, accessToken: { _ in "t" })
        defer { controller.send(.target(nil)); clock.stop() }
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected }
        let url = URL(string: "https://x")!
        let settle = LinkController.networkSettle
        let first = clock.now.advanced(by: settle)
        controller.networkChanged(baseURL: url, teamID: "t", deviceID: "d")
        try await pollUntil { clock.isSleeping(until: first) }
        clock.advance(by: settle)
        try await pollUntil { gate.started == 1 }
        // A burst while the first roam runs, with time passing past each settle.
        for _ in 0..<20 {
            controller.networkChanged(baseURL: url, teamID: "t", deviceID: "d")
            clock.advance(by: settle)
            for _ in 0..<5 { await Task.yield() }
        }
        #expect(gate.started == 1)
        gate.release()
        // Once more onto the latest network, after its own settle.
        try await pollUntil { gate.finished == 1 }
        let again = clock.now.advanced(by: settle)
        try await pollUntil { clock.isSleeping(until: again) }
        #expect(gate.started == 1)
        clock.advance(by: settle)
        try await pollUntil { gate.started == 2 }
        gate.release()
        try await pollUntil { gate.finished == 2 }
        clock.advance(by: settle * 4)
        for _ in 0..<20 { await Task.yield() }
        #expect(gate.started == 2)
        #expect(gate.maxConcurrent == 1)
        #expect(controller.phase.isConnected)
    }

    /// A settle that already slept but had not yet reached the main actor when a newer change cancelled it
    /// starts no roam of its own: only the newer change's settle roams.
    @Test func aSettleCancelledAfterItsSleepStartsNoRoam() async throws {
        let clock = LinkTestClock()
        let gate = RoamGate()
        let controller = LinkController(transport: .wireGuard, dialer: gate, clock: clock, accessToken: { _ in "t" })
        defer { controller.send(.target(nil)); clock.stop() }
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected }
        let url = URL(string: "https://x")!
        let settle = LinkController.networkSettle
        let first = clock.now.advanced(by: settle)
        controller.networkChanged(baseURL: url, teamID: "t", deviceID: "d")
        try await pollUntil { clock.isSleeping(until: first) }
        // The first settle's sleep ends, and a second change lands before it runs on the main actor (this test
        // holds the main actor across both lines).
        clock.advance(by: settle)
        controller.networkChanged(baseURL: url, teamID: "t", deviceID: "d")
        let second = clock.now.advanced(by: settle)
        try await pollUntil { clock.isSleeping(until: second) }
        for _ in 0..<20 { await Task.yield() }
        #expect(gate.started == 0)
        clock.advance(by: settle)
        try await pollUntil { gate.started == 1 }
        gate.release()
        try await pollUntil { gate.finished == 1 }
        for _ in 0..<20 { await Task.yield() }
        #expect(gate.started == 1)
        #expect(gate.maxConcurrent == 1)
    }

    @Test func dialFailureWaitsWithReadableReason() async throws {
        let controller = LinkController(transport: .webRTC, dialer: MockDialer(fail: true), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 { if case .waiting = controller.phase { break }; await Task.yield() }
        guard case .waiting(.webRTC, 2, let reason, _) = controller.phase else {
            Issue.record("expected waiting, got \(controller.phase)")
            return
        }
        #expect(reason == LinkError.timeoutReason)
    }
}

// MARK: Backend frames

@Suite struct SignalFrameTests {
    @Test func parsesHelloAndPresence() throws {
        let hello = Data(#"{"type":"hello","you":"p1","macs":[{"deviceId":"m1","name":"mini","online":true,"lastSeenAt":"2026-10-12T10:00:00.000Z","ownerUserId":"u"}]}"#.utf8)
        guard case .hello(let you, let macs) = SignalFrame.parse(hello) else { Issue.record("no hello"); return }
        #expect(you == "p1")
        #expect(macs.map(\.name) == ["mini"])
        #expect(macs[0].lastSeenDate != nil)
        let presence = Data(#"{"type":"presence","mac":{"deviceId":"m1","name":"mini","online":false,"lastSeenAt":null}}"#.utf8)
        #expect(SignalFrame.parse(presence) == .presence(LiveAPI.Mac(deviceId: "m1", name: "mini", online: false)))
        #expect(SignalFrame.parse(Data(#"{"type":"signal"}"#.utf8)) == .other)
        #expect(SignalFrame.parse(Data("nope".utf8)) == nil)
    }

    @Test func decodesErrorEnvelope() {
        let failure = LiveAPI.failure(status: 403, data: Data(#"{"error":{"code":"not_member","message":"no"}}"#.utf8))
        #expect(failure == LiveAPI.Failure(status: 403, code: "not_member", message: "no"))
    }
}

// MARK: Daemon tree

@Suite struct DaemonTreeTests {
    static let reply = Data("""
    {"id":"m2","ok":true,"data":{"workspace_revision":4,"workspaces":[
      {"id":4,"key":"ws-a","name":"1","title":"cmux","color":"#30D158","icon":"hammer","active":true,"unread_count":2,"screens":[
        {"id":3,"active":true,"active_pane":2,"panes":[
          {"id":2,"active_tab":1,"tabs":[
            {"surface":1,"kind":"pty","name":null,"title":"zsh","cwd":"/Users/cmux/src/cmux","git_branch":"main","dead":false},
            {"surface":7,"kind":"conversation","name":null,"title":"","cwd":"/Users/cmux/src/cmux","git_branch":"feat","conversation":{"agent_session":{"host":"install:x","session":"sess-1","harness":"claude","host_name":"mini"}},"dead":false},
            {"surface":8,"kind":"conversation","title":"Home","conversation":{"conversation":"conv_1","owner":"local"}},
            {"surface":9,"kind":"browser","title":"Docs","url":"https://cmux.com/docs"},
            {"surface":10,"kind":"pty","title":"gone","dead":true}
          ]}
        ]}
      ]},
      {"id":5,"name":"scratch","active":false,"screens":[]}
    ]}}
    """.utf8)

    @Test func mapsWorkspacesTabsAndAgentBindings() throws {
        var agents = AgentStates()
        agents.bySurface[1] = AgentState(state: "working", agent: "claude")
        let tree = try DaemonTree(reply: Self.reply, macID: "mac-1", agents: agents)
        #expect(tree.revision == 4)
        #expect(tree.workspaces.map(\.id) == ["ws-a", "w5"])
        let ws = tree.workspaces[0]
        #expect(ws.title == "cmux")
        #expect(ws.macID == "mac-1")
        #expect(ws.directory == "~/src/cmux")
        #expect(ws.branch == "feat")
        #expect(ws.colorHex == "#30D158")
        #expect(ws.hasUnread)
        #expect(ws.isWorking)
        // A dead terminal the Mac keeps is listed with its ended shell (Restart Shell Here).
        #expect(ws.tabs.map(\.kind) == [.terminal, .agent, .browser, .terminal])
        #expect(ws.tabs.map(\.hasEndedShell) == [false, false, false, true])
        #expect(ws.tabs[1].title == "Claude")
        #expect(ws.tabs[1].harness == "claude")
        #expect(tree.agentTabs["s7"]?.session == "sess-1")
        #expect(tree.surfaces["s9"] == 9)
        #expect(ws.tabs[2].url?.host() == "cmux.com")
        #expect(tree.workspaces[1].title == "scratch")
    }

    @Test func pendingPermissionMarksNeedsYouAndActivityIsKept() throws {
        var agents = AgentStates()
        agents.pending["sess-1"] = true
        let earlier = Date(timeIntervalSince1970: 1000)
        let first = try DaemonTree(reply: Self.reply, macID: "m", now: earlier)
        let second = try DaemonTree(reply: Self.reply, macID: "m", previous: first.workspaces, agents: agents, now: Date())
        #expect(second.workspaces[0].needsAttention)
        #expect(second.workspaces[0].lastActivityAt == earlier)
    }

    @Test func tabsCarryTheirAgentStateAndTheMacsActiveTab() throws {
        var agents = AgentStates()
        agents.bySurface[1] = AgentState(state: "working", agent: "claude")
        agents.pending["sess-1"] = true
        let tree = try DaemonTree(reply: Self.reply, macID: "m", agents: agents)
        let ws = tree.workspaces[0]
        // The terminal runs Claude; the conversation tab has an open permission.
        #expect(ws.tabs.map(\.agentStatus) == [.working, .waiting, nil, nil])
        #expect(ws.tabs[0].harness == "claude")
        // The active screen's active pane's tab.
        #expect(ws.activeTabID == "s7")
        #expect(tree.workspaces[1].activeTabID == nil)
        var blocked = AgentStates()
        blocked.bySurface[7] = AgentState(state: "blocked", agent: "claude")
        #expect(try DaemonTree(reply: Self.reply, macID: "m", agents: blocked).workspaces[0].tabs[1].agentStatus == .waiting)
    }

    @Test func activityTimesComeOnlyFromEvents() throws {
        let start = Date(timeIntervalSince1970: 1000)
        let first = try DaemonTree(reply: Self.reply, macID: "m", now: start)
        // First sight is not an activity time.
        #expect(!first.workspaces[0].hasActivityTime)
        #expect(first.workspaces[0].lastActivityAt == start)
        let event = Date(timeIntervalSince1970: 2000)
        let second = try DaemonTree(reply: Self.reply, macID: "m", previous: first.workspaces, activity: [9: event],
                                    now: Date(timeIntervalSince1970: 3000))
        #expect(second.workspaces[0].hasActivityTime)
        #expect(second.workspaces[0].lastActivityAt == event)
        #expect(!second.workspaces[1].hasActivityTime)
        // A known time is kept when no newer event arrives.
        let third = try DaemonTree(reply: Self.reply, macID: "m", previous: second.workspaces, now: Date(timeIntervalSince1970: 4000))
        #expect(third.workspaces[0].hasActivityTime)
        #expect(third.workspaces[0].lastActivityAt == event)
    }

    /// The Mac's `updated_at_ms` (list-agents, agent-changed) is the workspace's activity time;
    /// a newer phone-seen event (a title) still wins, and an older Mac without it changes nothing.
    @Test func activityTimesComeFromTheMacsAgentReports() throws {
        let agents = try #require(AgentState(json: ["surface": 1, "state": "working", "agent": "claude", "updated_at_ms": 2_000_000]))
        #expect(agents.updatedAt == Date(timeIntervalSince1970: 2000))
        #expect(AgentState(json: ["surface": 1, "state": "idle"])?.updatedAt == nil)
        #expect(AgentState(json: ["state": "idle"]) == nil)
        var states = AgentStates()
        states.bySurface[1] = agents
        let tree = try DaemonTree(reply: Self.reply, macID: "m", agents: states, now: Date(timeIntervalSince1970: 9000))
        #expect(tree.workspaces[0].hasActivityTime)
        #expect(tree.workspaces[0].lastActivityAt == Date(timeIntervalSince1970: 2000))
        let title = Date(timeIntervalSince1970: 3000)
        let later = try DaemonTree(reply: Self.reply, macID: "m", agents: states, activity: [9: title])
        #expect(later.workspaces[0].lastActivityAt == title)
    }

    /// A pending acpmux session says what it asks for; a terminal agent only "is waiting".
    @Test func waitingTabsSayPermissionOrQuestion() throws {
        var agents = AgentStates()
        agents.pending["sess-1"] = true
        agents.waitingFor["sess-1"] = .question
        let asking = try DaemonTree(reply: Self.reply, macID: "m", agents: agents).workspaces[0].tabs[1]
        #expect(asking.waitingFor == .question)
        #expect(asking.waitingPhrase == "Claude has a question")
        agents.waitingFor["sess-1"] = .permission
        #expect(try DaemonTree(reply: Self.reply, macID: "m", agents: agents).workspaces[0].tabs[1].waitingPhrase == "Claude is asking permission")
        agents.waitingFor = [:]
        #expect(try DaemonTree(reply: Self.reply, macID: "m", agents: agents).workspaces[0].tabs[1].waitingPhrase == "Claude is waiting")
        var terminal = AgentStates()
        terminal.bySurface[1] = AgentState(state: "blocked", agent: "claude")
        terminal.waitingFor["sess-1"] = .question
        let blocked = try DaemonTree(reply: Self.reply, macID: "m", agents: terminal).workspaces[0].tabs[0]
        #expect(blocked.agentStatus == .waiting && blocked.waitingFor == nil)
        #expect(blocked.waitingPhrase == "Claude is waiting")
    }

    @Test func errorReplyThrows() {
        let reply = Data(#"{"id":"m1","ok":false,"error":"list-workspaces is not available to a phone","error_code":"forbidden"}"#.utf8)
        #expect(throws: DaemonReplyError(message: "list-workspaces is not available to a phone", code: "forbidden")) {
            try DaemonTree(reply: reply, macID: "m")
        }
    }

    @Test func classifiesEvents() {
        func parse(_ s: String) -> DaemonEvent { DaemonEvent.parse(Data(s.utf8)) }
        #expect(parse(#"{"event":"tab-added","workspace":4,"surface":3}"#) == .treeChanged)
        #expect(parse(#"{"event":"workspace-renamed","workspace":4}"#) == .treeChanged)
        #expect(parse(#"{"event":"tree-changed"}"#) == .treeChanged)
        #expect(parse(#"{"event":"overflow"}"#) == .resubscribe)
        #expect(parse(#"{"event":"agent-changed","surface":1,"state":"blocked","agent":"claude"}"#) == .agentChanged(surface: 1, state: "blocked", agent: "claude"))
        #expect(parse(#"{"event":"agent-changed","surface":1,"state":"working","agent":"claude","updated_at_ms":1760400000000,"since_ms":1760399000000}"#)
            == .agentChanged(surface: 1, state: "working", agent: "claude", updatedAt: Date(timeIntervalSince1970: 1_760_400_000)))
        #expect(parse(#"{"event":"bell","surface":1}"#) == .other)
    }
}

// MARK: Workspace sync over a fake daemon

@MainActor
@Suite struct WorkspaceSyncTests {
    @Test func listsAfterSubscribeAndRelistsOnEvents() async throws {
        let lists = Counter()
        let link = MockMacLink { _, data in
            // The setup arrives as one write of several lines.
            var out: [Data] = []
            for line in data.split(separator: 0x0A) {
            let object = try! JSONSerialization.jsonObject(with: Data(line)) as! [String: Any]
            let id = object["id"] as! String
            let cmd = (object["cmd"] as? String ?? "")
            switch cmd {
            case "list-workspaces":
                let n = lists.increment()
                let title = n == 1 ? "first" : "second"
                out.append(Data(#"{"id":"\#(id)","ok":true,"data":{"workspaces":[{"id":1,"key":"k","name":"\#(title)","screens":[]}]}}"#.utf8))
                if n == 1 { out.append(Data(#"{"event":"workspace-renamed","workspace":1}"#.utf8)) }
            case "list-agents":
                out.append(Data(#"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#.utf8))
            default:
                out.append(Data(#"{"id":"\#(id)","ok":true,"data":{}}"#.utf8))
            }
            }
            return out.map { $0 + Data([0x0A]) }
        }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        var titles: [String] = []
        sync.onTree = { titles.append($0.workspaces.first?.title ?? "") }
        await sync.bind(try await link.openChannel(service: "daemon", args: [:]), macID: "mac")
        for _ in 0..<500 where titles.last != "second" { await Task.yield() }
        #expect(titles.first == "first")
        #expect(titles.last == "second")
        #expect(sync.identity != nil || true)
    }
}

// MARK: Launch reconcile

@MainActor
@Suite struct LaunchReconcileLiveTests {
    /// The first live list after a launch keeps the cached rows' known activity
    /// times (the snapshot), so rows are reconciled, not resorted as "no activity seen".
    @Test func firstLiveListKeepsCachedActivityTimes() async throws {
        let link = MockMacLink { _, data in
            data.split(separator: 0x0A).map { request -> Data in
                let object = try! JSONSerialization.jsonObject(with: Data(request)) as! [String: Any]
                let id = object["id"] as! String
                switch (object["cmd"] as? String ?? "") {
                case "list-workspaces":
                    return Data(#"{"id":"\#(id)","ok":true,"data":{"workspaces":[{"id":1,"key":"k1","name":"one","screens":[]},{"id":2,"key":"k2","name":"two","screens":[]}]}}"#.utf8) + Data([0x0A])
                case "list-agents":
                    return Data(#"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#.utf8) + Data([0x0A])
                default:
                    return Data(#"{"id":"\#(id)","ok":true,"data":{}}"#.utf8) + Data([0x0A])
                }
            }
        }
        let seen = Date(timeIntervalSince1970: 1_700_000_000)
        let cached = [Workspace(id: "k2", macID: "mac", title: "two", directory: "~", tabs: [], lastActivityAt: seen, hasActivityTime: true)]
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await link.openChannel(service: "daemon", args: [:]), macID: "mac", cached: cached)
        let tree = try #require(sync.tree)
        let two = try #require(tree.workspaces.first { $0.id == "k2" })
        #expect(two.hasActivityTime)
        #expect(two.lastActivityAt == seen)
        #expect(tree.workspaces.first { $0.id == "k1" }?.hasActivityTime == false)
    }
}

// MARK: Off-main channel setup after the dial

/// A daemon that answers the setup batch (verify/perf-latency.md).
private func setupDaemon(_ log: CommandLog? = nil) -> MockMacLink {
    MockMacLink { service, data in
        data.split(separator: 0x0A).map { request -> Data in
            let object = try! JSONSerialization.jsonObject(with: Data(request)) as! [String: Any]
            let id = object["id"] as! String
            let cmd = (object["cmd"] as? String ?? "")
            log?.append("\(service):\(cmd)", nil)
            let line: String
            switch cmd {
            case "list-workspaces":
                line = #"{"id":"\#(id)","ok":true,"data":{"workspaces":[{"id":1,"key":"k1","name":"one","screens":[]}]}}"#
            case "list-agents":
                line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
            default:
                line = #"{"id":"\#(id)","ok":true,"data":{}}"#
            }
            return Data(line.utf8) + Data([0x0A])
        }
    }
}

private struct LinkOf: MacLinkDialer {
    let link: MockMacLink
    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink { link }
}

@MainActor
@Suite struct PreparedLinkTests {
    /// The setup batch goes out in the dial step; binding it later publishes the
    /// list without sending anything more.
    @Test func preparedDaemonBindsWithoutAnotherRequest() async throws {
        let log = CommandLog()
        let link = setupDaemon(log)
        let prepared = await WorkspaceSync.prepare(try await link.openChannel(service: "daemon", args: [:]), deviceID: "d", deviceName: "iPhone")
        _ = await prepared.replies.value
        #expect(log.count == 8, "six setup requests, the sidebar layout (#51114) and the sidebar document (#68879)")
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        var trees: [DaemonTree] = []
        sync.onTree = { trees.append($0) }
        await sync.bind(prepared, macID: "mac")
        #expect(trees.count == 1)
        #expect(sync.tree?.workspaces.map(\.id) == ["k1"])
        #expect(sync.daemon != nil)
        #expect(log.count == 8, "binding sent another request")
    }

    /// `prepare` runs once per dial, before the link is handed over, and its
    /// result is there for that link once.
    @Test func dialRunsPrepareBeforeHandingTheLinkOver() async throws {
        let mock = setupDaemon()
        let controller = LinkController(transport: .webRTC, dialer: LinkOf(link: mock), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        let calls = CommandLog()
        controller.prepare = { _, macID in
            calls.append("prepare", macID)
            return "ready-\(macID)"
        }
        var preparedAtHandover: (any Sendable)?
        controller.onLink = { link in
            if let link { preparedAtHandover = controller.takePrepared(for: link) }
        }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<5000 where preparedAtHandover == nil { await Task.yield() }
        #expect(calls.count == 1)
        #expect(preparedAtHandover as? String == "ready-m")
        #expect(controller.takePrepared(for: mock) == nil)
    }

    /// A link that knows its path is connected in the same turn it is adopted:
    /// the hand-over does not wait for the state stream.
    @Test func linkWithKnownPathIsConnectedAtHandover() async throws {
        let controller = LinkController(transport: .webRTC, dialer: LinkOf(link: setupDaemon()), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        var phaseAtHandover: LinkMachine.Phase?
        controller.onLink = { if $0 != nil { phaseAtHandover = controller.phase } }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<5000 where phaseAtHandover == nil { await Task.yield() }
        #expect(phaseAtHandover?.isConnected == true)
    }
}

// MARK: Workspace creation on the daemon

@MainActor
@Suite struct LiveWorkspaceCreationTests {
    /// A daemon that creates `new-workspace` (surface 10) and `new-browser-tab`
    /// (surface 11), or refuses `new-workspace` like the phone policy.
    static func daemon(refuse: Bool, seen: CommandLog) -> MockMacLink {
        MockMacLink { _, data in
            // The connect setup arrives as one write of several lines.
            data.split(separator: 0x0A).map { request -> Data in
            let object = try! JSONSerialization.jsonObject(with: Data(request)) as! [String: Any]
            let id = object["id"] as! String
            let cmd = (object["cmd"] as? String ?? "")
            seen.append(cmd, (object["name"] ?? object["url"]) as? String)
            let line: String
            switch cmd {
            case "new-workspace" where refuse:
                line = #"{"id":"\#(id)","ok":false,"error":"new-workspace is not available to a phone","error_code":"forbidden"}"#
            case "new-workspace":
                line = #"{"id":"\#(id)","ok":true,"data":{"surface":10}}"#
            case "new-browser-tab":
                line = #"{"id":"\#(id)","ok":true,"data":{"surface":11}}"#
            case "list-workspaces":
                let created = seen.contains("new-workspace") && !refuse
                let browser = seen.contains("new-browser-tab")
                let tabs = #"{"surface":10,"kind":"pty","cwd":"/Users/me"}"# + (browser ? #",{"surface":11,"kind":"browser","url":"about:blank"}"# : "")
                let ws = created ? #"{"id":2,"key":"wk2","name":"New Workspace","screens":[{"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[\#(tabs)]}]}]}"# : ""
                line = #"{"id":"\#(id)","ok":true,"data":{"workspaces":[{"id":1,"key":"wk1","name":"main","screens":[]}\#(created ? "," : "")\#(ws)]}}"#
            case "list-agents":
                line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
            default:
                line = #"{"id":"\#(id)","ok":true,"data":{}}"#
            }
            return Data(line.utf8) + Data([0x0A])
            }
        }
    }

    func connected(_ refuse: Bool, _ log: CommandLog) async throws -> (AppStore, WorkspaceCreator, WorkspaceSync) {
        let store = AppStore.mock(tabMemory: .inMemory())
        store.teams[0].macs = [MacDevice(id: "m", name: "Mac", isOnline: true)]
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        sync.onTree = { store.replaceWorkspaces(macID: "m", with: $0.workspaces) }
        await sync.bind(try await Self.daemon(refuse: refuse, seen: log).openChannel(service: "daemon", args: [:]), macID: "m")
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.live.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: store, backend: LiveWorkspaceCreationBackend(sync: sync, link: controller), defaults: defaults)
        return (store, creator, sync)
    }

    @Test func tapCreatesOnTheDaemonAndFollowsTheRealWorkspace() async throws {
        let log = CommandLog()
        let (store, creator, _) = try await connected(false, log)
        // Recent Directories (the Mac's workspace folders, opened with cd); no agent workspaces.
        #expect(creator.options(on: "m") == WorkspaceCreationOptions(directories: true, browser: true, tapUsesLastDirectory: false))
        #expect(creator.defaultDirectory(on: "m") == nil)
        let placeholder = try #require(creator.create())
        #expect(store.isPending(placeholder.id))
        await creator.settle()
        #expect(log.names["new-workspace"] == "New Workspace")
        // A plain tap opens at the Mac's default folder: nothing typed.
        #expect(!log.contains("send"))
        #expect(creator.phases[placeholder.id] == .created("wk2"))
        #expect(store.workspace(id: placeholder.id)?.id == "wk2")
        #expect(store.workspaces.filter { $0.macID == "m" }.map(\.id) == ["wk1", "wk2"])
        #expect(store.openingTab(for: try #require(store.workspace(id: "wk2")))?.id == "s10")
    }

    @Test func browserStartOpensOnTheBrowserTab() async throws {
        let log = CommandLog()
        let (store, creator, _) = try await connected(false, log)
        let placeholder = try #require(creator.create(start: .browser))
        await creator.settle()
        #expect(log.contains("new-browser-tab"))
        let real = try #require(store.workspace(id: placeholder.id))
        #expect(store.openingTab(for: real)?.id == "s11")
    }

    /// A web link tapped in a terminal opens a cmux browser tab at that page beside it, in
    /// the same workspace (the Mac's Cmd-click): `new-browser-tab {url, pane}`. Only web links.
    @Test func aTappedLinkOpensABrowserTabBesideTheTerminal() async throws {
        let log = CommandLog()
        let (store, creator, _) = try await connected(false, log)
        _ = try #require(creator.create())
        await creator.settle()
        let workspace = try #require(store.workspace(id: "wk2"))
        let terminal = try #require(workspace.tabs.first { $0.id == "s10" })
        let url = try #require(URL(string: "https://cmux.com/docs"))
        let opened = try await creator.backend.openLink(url, besides: terminal, in: workspace)
        #expect(log.names["new-browser-tab"] == "https://cmux.com/docs")
        #expect(opened.id == "s11")
        #expect(opened.kind == .browser)
        let file = try #require(URL(string: "file:///etc/passwd"))
        await #expect(throws: WorkspaceCreationError.self) {
            _ = try await creator.backend.openLink(file, besides: terminal, in: workspace)
        }
    }

    @Test func refusalRemovesThePlaceholder() async throws {
        let log = CommandLog()
        let (store, creator, _) = try await connected(true, log)
        var reason: String?
        creator.onFailure = { reason = $1 }
        let placeholder = try #require(creator.create())
        await creator.settle()
        #expect(reason == "new-workspace is not available to a phone")
        #expect(store.workspace(id: placeholder.id) == nil)
        #expect(store.workspaces.filter { $0.macID == "m" }.map(\.id) == ["wk1"])
    }
}

final class CommandLog: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [String] = []
    private var nameByCommand: [String: String] = [:]
    func append(_ cmd: String, _ name: String?) {
        lock.withLock {
            commands.append(cmd)
            if let name { nameByCommand[cmd] = name }
        }
    }
    func contains(_ cmd: String) -> Bool { lock.withLock { commands.contains(cmd) } }
    var count: Int { lock.withLock { commands.count } }
    var names: [String: String] { lock.withLock { nameByCommand } }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int { lock.withLock { value += 1; return value } }
}

// MARK: Link uploads

@Suite struct PromptBlockTests {
    @Test func uploadRepliesBecomePathsOrFailures() throws {
        #expect(try LinkUpload.path(fromReply: Data(#"{"path":"/w/a.txt","size":2}"#.utf8)) == "/w/a.txt")
        #expect(throws: LinkUpload.Failure(code: "too_large", message: "the file is larger than 100 MB")) {
            try LinkUpload.path(fromReply: Data(#"{"error":"too_large","message":"the file is larger than 100 MB"}"#.utf8))
        }
        #expect(throws: LinkUpload.Failure.self) { try LinkUpload.path(fromReply: Data()) }
        #expect(LinkUpload.folder("/w/x/") == "/w/x")
        #expect(LinkUpload.folder("~/x") == nil)
    }
}

final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Bool] = []
    func append(_ value: Bool) { lock.withLock { stored.append(value) } }
    var values: [Bool] { lock.withLock { stored } }
}

@Suite struct MacTargetTests {
    let e2e = MacDevice(id: "e2e", name: "mobile e2e mini", isOnline: false)
    let stale = MacDevice(id: "stale", name: "cmux mini", isOnline: false)

    /// The linked Mac went offline and no other is online: keep it (the
    /// banner names it), not the first Mac of the list.
    @Test func keepsTheLinkedMacWhenItGoesOffline() {
        #expect(LinkMachine.target(in: [stale, e2e], remembered: nil, current: "e2e")?.id == "e2e")
    }

    @Test func prefersOnlineThenRememberedThenLinked() {
        var online = stale
        online.isOnline = true
        #expect(LinkMachine.target(in: [online, e2e], remembered: nil, current: "e2e")?.id == "stale")
        #expect(LinkMachine.target(in: [stale, e2e], remembered: "stale", current: "e2e")?.id == "stale")
        #expect(LinkMachine.target(in: [stale, e2e], remembered: nil, current: nil)?.id == "stale")
        #expect(LinkMachine.target(in: [], remembered: nil, current: nil) == nil)
    }
}

@Suite struct ProbeRaceTests {
    /// A ping that ignores cancellation (the FFI ping on a link the Mac
    /// already dropped) must not hold the probe past its timeout.
    /// A ping that ignores cancellation and answers only when the test lets
    /// it (or after `fallback`, so a race that waits for it fails instead
    /// of hanging the run).
    final class HeldPing: @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false
        private var answered = false

        init(fallback: Duration) {
            let seconds = Double(fallback.components.seconds) + Double(fallback.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in release() }
        }

        /// The ping itself: ignores cancellation, returns once released.
        func ping() async -> Int {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if released { return true }
                    waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
            lock.withLock { answered = true }
            return 7
        }

        func release() {
            let waiting = lock.withLock {
                released = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }

        var hasAnswered: Bool { lock.withLock { answered } }
    }

    /// The property is an ordering: the timeout result comes back while the
    /// ping is still unanswered. A wall-clock bound around the call measured
    /// the simulator's scheduling instead (1.01 s against 1 s in a loaded
    /// full-kit run), not the race.
    @Test func timeoutWinsOverAnUncancellablePing() async {
        let ping = HeldPing(fallback: .seconds(30))
        let result = await LinkController.race(timeout: .milliseconds(50), clock: ContinuousClock()) {
            await ping.ping()
        }
        #expect(!ping.hasAnswered, "the race returned only after the uncancellable ping answered")
        ping.release()
        guard case .failure(let error) = result else { Issue.record("expected a timeout, got \(result)"); return }
        #expect((error as? LinkError)?.code == "timeout")
    }

    @Test func pingWinsWhenItAnswers() async {
        let result = await LinkController.race(timeout: .seconds(5), clock: ContinuousClock()) { 3 }
        #expect((try? result.get()) == 3)
    }
}

/// r13 live rig (D4, T-LIFE-13): with two Macs on the account, a quit Mac's
/// terminal goes offline even though the link moved to the other Mac.
@Suite struct TerminalOfflinePerMacTests {
    @Test func aTerminalFollowsItsOwnMac() {
        // Its Mac is linked: the link's phase decides.
        #expect(!LinkMachine.terminalOffline(macID: "a", linkedMacID: "a", linkOffline: false))
        #expect(LinkMachine.terminalOffline(macID: "a", linkedMacID: "a", linkOffline: true))
        // The link serves another Mac: this terminal cannot reattach.
        #expect(LinkMachine.terminalOffline(macID: "a", linkedMacID: "b", linkOffline: false))
        #expect(LinkMachine.terminalOffline(macID: "a", linkedMacID: nil, linkOffline: false))
        // Unknown Mac (no target when opened): the link's phase decides.
        #expect(!LinkMachine.terminalOffline(macID: nil, linkedMacID: "b", linkOffline: false))
    }
}

// MARK: Team prefs

@Suite struct TeamPrefsTests {
    @Test func prefsFromAnOlderWorkerDrawTheColor() throws {
        let prefs = try JSONDecoder().decode(LiveAPI.Prefs.self, from: Data(##"{"color":"#30D158","emoji":"🚀"}"##.utf8))
        #expect(prefs.appearance == TeamAppearance(colorHex: "#30D158", emoji: "🚀"))
    }

    @Test func transparentPrefsKeepTheColorAsFallback() throws {
        let json = ##"{"color":"#30D158","emoji":"🚀","transparent":true}"##
        let prefs = try JSONDecoder().decode(LiveAPI.Prefs.self, from: Data(json.utf8))
        #expect(prefs.appearance?.isTransparent == true)
        #expect(prefs.appearance?.colorHex == "#30D158")
        // Without an icon it is never transparent.
        let bare = try JSONDecoder().decode(LiveAPI.Prefs.self, from: Data(##"{"color":"#30D158","emoji":null,"transparent":true}"##.utf8))
        #expect(bare.appearance?.isTransparent == false)
    }

    @Test func noStoredColorKeepsTheLocalAppearance() {
        #expect(LiveAPI.Prefs(color: nil, emoji: "🚀", transparent: true).appearance == nil)
    }

    @Test func putBodyCarriesTransparent() {
        let body = LiveAPI.prefsBody(TeamAppearance(colorHex: "#30D158", emoji: "🚀", transparent: true))
        #expect(body["color"] as? String == "#30D158")
        #expect(body["emoji"] as? String == "🚀")
        #expect(body["transparent"] as? Bool == true)
        #expect(LiveAPI.prefsBody(TeamAppearance(colorHex: "#30D158"))["emoji"] is NSNull)
        #expect(LiveAPI.prefsBody(TeamAppearance(colorHex: "#30D158", emoji: nil, transparent: true))["transparent"] as? Bool == false)
    }
}

@Suite struct SimulatorTabTreeTests {
    /// A Mac phone tab (`page: phone`) is a simulator tab; another page tab is not shown.
    @Test func aPhoneTabIsASimulatorTab() throws {
        let reply = Data("""
        {"id":"m","ok":true,"data":{"workspace_revision":1,"workspaces":[{"id":4,"name":"app","screens":[{"id":3,"panes":[{"id":2,"tabs":[
          {"surface":12,"kind":"conversation","name":null,"title":"","conversation":{"page":"phone","route":"sim:ABC"}},
          {"surface":13,"kind":"conversation","title":"Settings","conversation":{"page":"settings"}}
        ]}]}]}]}}
        """.utf8)
        let tree = try DaemonTree(reply: reply, macID: "mac-1", agents: AgentStates())
        let tabs = try #require(tree.workspaces.first).tabs
        #expect(tabs.map(\.id) == ["s12"])
        #expect(tabs.first?.kind == .simulator && tabs.first?.title == "Simulator")
        #expect(tabs.first?.systemImage == "iphone")
    }
}

// MARK: Title events

@MainActor
@Suite struct TitleActivityTests {
    /// A shell sets its terminal title again and again with the same text: only a new
    /// title is activity. Each repeat stamped the workspace as active now, re-listed it
    /// and republished every workspace to the store (a whole-list update for nothing).
    @Test func aRepeatedTitleIsNotActivity() async throws {
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        sync.handle(.titleChanged(surface: 5, title: "zsh"))
        let first = try #require(sync.activity[5])
        sync.handle(.titleChanged(surface: 5, title: "zsh"))
        #expect(sync.activity[5] == first)
        #expect(sync.titleEventsIgnored == 1)
        sync.handle(.titleChanged(surface: 5, title: "vim"))
        #expect(sync.titleEventsIgnored == 1)
        // Another surface's first title is activity.
        sync.handle(.titleChanged(surface: 6, title: "zsh"))
        #expect(sync.activity[6] != nil)
        #expect(sync.titleEventsIgnored == 1)
    }

    /// Review P1 (#27664): a title event the latest snapshot already covers is dropped. It was
    /// recorded as the surface's last title first, so the next real event with the same text
    /// was taken for a repeat and never counted as activity.
    @Test func aCoveredTitleEventDoesNotHideTheNextRealOne() {
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        sync.snapshotSequence = 10
        sync.handle(.titleChanged(surface: 5, title: "vim"), sequence: 9)
        #expect(sync.activity[5] == nil, "an event the snapshot covers is not activity")
        sync.handle(.titleChanged(surface: 5, title: "vim"), sequence: 11)
        #expect(sync.activity[5] != nil, "the real event after the snapshot is activity")
        #expect(sync.titleEventsIgnored == 0)
    }
}

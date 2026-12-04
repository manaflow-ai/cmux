#if os(iOS)
import CmuxMobileDesign
import CmuxMobileTransport
import Testing
@testable import CmuxMobileLive

/// The Workspaces banner's rule (``LiveCoordinator/bannerStep``): a link blip says nothing, a link's
/// return flashes nothing, an outage past the shared quiet bound says so, and states (an offline
/// Mac, a signed-out account) show at once. The redundant-UI audit (2026-12-04): the phone flashed
/// "✓ Connected" for 1.5 s after every reconnect and said "Reconnecting…" on every blip and cold
/// launch; the Mac shows neither.
@MainActor
@Suite struct LinkBannerStepTests {
    func step(_ phase: LinkMachine.Phase, everConnected: Bool = true, current: ConnectionBannerState? = nil,
              down: Duration = .zero) -> LiveCoordinator.BannerStep {
        LiveCoordinator.bannerStep(for: phase, macName: "Studio", macID: "m1", everConnected: everConnected,
                                   wasConnected: everConnected, relayAvailable: true, current: current, down: down)
    }

    @Test func aReturnClearsTheBannerWithNoConnectedFlash() {
        #expect(step(.connected(.wireGuard, .direct, rttMillis: 12), current: .reconnecting(to: "Studio", identity: "m1"))
                == .show(nil))
        #expect(step(.idle) == .show(nil))
    }

    @Test func aDropWaitsOutTheQuietBound() {
        #expect(step(.connecting(.wireGuard, attempt: 2))
                == .after(QuietStatusGate.threshold, .reconnecting(to: "Studio", identity: "m1")))
        #expect(step(.connecting(.wireGuard, attempt: 2), down: .seconds(3))
                == .after(.seconds(7), .reconnecting(to: "Studio", identity: "m1")))
        let waiting = LinkMachine.Phase.waiting(.wireGuard, attempt: 2, reason: "timeout", retryIn: .seconds(2))
        #expect(step(waiting, down: .seconds(4)) == .after(.seconds(6), .reconnecting(to: "Studio", identity: "m1")))
    }

    @Test func anOutagePastTheBoundShowsAtOnce() {
        #expect(step(.connecting(.wireGuard, attempt: 3), down: .seconds(12))
                == .show(.reconnecting(to: "Studio", identity: "m1")))
        // A banner already up follows the phase at once.
        let late = LiveCoordinator.reconnectingAttempts + 1
        let waiting = LinkMachine.Phase.waiting(.wireGuard, attempt: late, reason: "timeout", retryIn: .seconds(30))
        #expect(step(waiting, current: .reconnecting(to: "Studio", identity: "m1"), down: .seconds(40))
                == .show(ConnectionBannerState.connectionFailed.identified("m1")))
    }

    @Test func aFirstDialSaysConnectingNotReconnecting() {
        #expect(step(.connecting(.wireGuard, attempt: 1), everConnected: false, down: .seconds(11))
                == .show(.connecting(to: "Studio", identity: "m1")))
        #expect(ConnectionBannerState.connecting(to: "Studio").text == "Connecting…")
    }

    @Test func statesShowAtOnce() {
        #expect(step(.macOffline) == .show(.macOffline("Studio", identity: "m1")))
        #expect(step(.signedOut) == .show(.signedOut))
        let offline = LinkController.reason(LinkError(code: "offline", message: ""))
        #expect(step(.waiting(.wireGuard, attempt: 2, reason: offline, retryIn: .seconds(2)))
                == .show(.macOffline("Studio", identity: "m1")))
    }
}
#endif

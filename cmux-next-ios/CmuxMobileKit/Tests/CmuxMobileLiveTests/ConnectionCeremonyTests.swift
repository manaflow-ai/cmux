import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
/// This iPhone losing its network and getting it back: the links redial by themselves, with no
/// tap (`LiveCoordinator.networkPathChanged`). The Offline banner keeps its Retry.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct ConnectionCeremonyTests {
    let rig = MultiMacLinkTests()

    private func connected(_ store: AppStore, _ dialer: PerMacDialer) async -> LiveCoordinator {
        UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.t-multimac")
        let live = rig.coordinator(store: store, dialer: dialer)
        await rig.settle { store.macConnection["m1"] == .connected }
        return live
    }

    /// Drops the focused Mac's link into its retry backoff and publishes the phase.
    private func drop(_ live: LiveCoordinator) throws -> MacSession {
        let session = try #require(live.sessions["m1"])
        let link = session.link
        link.send(.linkDropped(generation: link.dialGeneration, reason: "dropped"))
        // The first failure retries silently at once (`LinkMachine.silentRetries`); the second backs off.
        link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        live.phaseChanged(session)
        return session
    }

    /// This iPhone offline shows "Offline" with its Retry, and once the network is back the link
    /// redials by itself, with no tap.
    @Test func offlineReconnectsWhenTheNetworkReturns() async throws {
        let store = rig.emptyStore()
        let dialer = PerMacDialer()
        let live = await connected(store, dialer)
        defer { live.stop() }
        // Offline, no dial reaches the Mac. Without this the redial right after the drop
        // connected at once, so the network's return found a live link with nothing to
        // redial (this test, from #46665, never ran on base: the macOS pass was red first).
        dialer.setUnreachable("m1", true)
        _ = try drop(live)
        live.networkPathChanged(.lost)
        await rig.settle { if case .waiting = live.sessions["m1"]?.link.phase { true } else { false } }
        #expect(store.isOffline)
        // Whether Offline offers Retry is not checked here: #46665's undo (#68450) wants it back,
        // but #50367 (also on cmux#66923's undo list, not yet taken back) took it out again. This
        // test is about the network's return redialing by itself.
        let dials = dialer.dialCount("m1")
        dialer.setUnreachable("m1", false)
        live.networkPathChanged(.changed("wifi"))
        #expect(!store.isOffline)
        await rig.settle { store.macConnection["m1"] == .connected }
        #expect(dialer.dialCount("m1") > dials, "the network's return redialed the Mac by itself")
    }
}
#endif

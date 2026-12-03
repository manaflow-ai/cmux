import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileChief

/// No Cloud on the iPhone for now (CloudGate; Aziz, 2026-12-03: "also remove everything cloud related on
/// iOS. we will reimplement it at a much later time."): signing in starts no Cloud Chief and opens no Cloud
/// calls, whatever Cloud address the build carries. The Mac Chief stays the account's.
@MainActor
@Suite(.serialized) struct CloudRemovedTests {
    @Test func cloudIsOffInEveryBuild() {
        #expect(!CloudGate.enabled)
    }

    @Test func noBuildHasACloudConfig() {
        let base = ["CMUX_MOBILE_CLOUD_API_BASE": "https://cloud-api.cmux.dev"]
        #expect(ChiefCloudConfig.current(environment: base, buildSpace: .nightly) == nil)
        #expect(ChiefCloudConfig.current(environment: [:], buildSpace: .nightly) == nil)
    }

    /// Even handed a Cloud config, the sign-in keeps the Mac Chief only: no lookup, no Cloud calls.
    @Test func signingInStartsNoCloudChief() {
        let mac = ChiefSession(backend: ChiefOfflineBackend(), clock: ImmediateClock())
        let cloud = ChiefSession(backend: ChiefOfflineBackend(), clock: ImmediateClock())
        let sources = ChiefSources(mac: mac, cloud: cloud,
                                   selection: UserDefaults(suiteName: "CloudRemovedTests.\(UUID().uuidString)") ?? .standard)
        let config = ChiefCloudConfig(baseURL: URL(string: "https://cloud-api.cmux.dev")!) // crash-allow: test literal
        sources.start(userID: "user-1", config: config) { _ in "token" }
        #expect(sources.cloudState == .off)
        #expect(!sources.isCloudReady)
        #expect(sources.account == nil)
        #expect(sources.primary === mac)
        #expect(sources.activeUserID == "user-1")
        sources.stop()
    }
}

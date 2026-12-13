import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

#if os(iOS)
/// Settings → Transport → Connection reads each connected Mac's link report through the coordinator:
/// a connected Mac's report is in `AppStore.macLinkReport`, a Mac with no connected link has none,
/// and sign-out empties it and stops the reads.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct LinkReportLiveTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"
    let teamID = "t-report-\(UUID().uuidString.prefix(8))"

    /// Dials through `PerMacDialer`, and gives each Mac's link the reading `readings` names.
    final class ReportingDialer: MacLinkDialer, @unchecked Sendable {
        let inner = PerMacDialer()
        let readings: [String: LinkReading]
        init(readings: [String: LinkReading]) { self.readings = readings }

        func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
            let link = try await inner.dial(endpoint, transport: transport, accessToken: accessToken)
            (link as? MockMacLink)?.setReading(readings[endpoint.macDeviceID])
            return link
        }
    }

    func coordinator(store: AppStore, dialer: ReportingDialer, macs: [MacDevice]) -> LiveCoordinator {
        let snapshots = LiveSnapshotStore(directory: FileManager.default.temporaryDirectory
            .appending(path: "cmux-mobile-report-\(UUID().uuidString)"))
        let saved = Date(timeIntervalSince1970: 1_000)
        snapshots.save(LiveSnapshot(
            teamID: teamID, teamName: "One", macs: macs, linkedMacID: macs.first?.id,
            workspaces: Dictionary(uniqueKeysWithValues: macs.map { ($0.id, .init(workspaces: [], savedAt: saved)) })
        ), accountID: userID)
        snapshots.flush()
        return LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: dialer,
            feedStore: FeedStore(items: []), snapshots: snapshots
        )
    }

    func settle(_ done: () -> Bool) async {
        while !done(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
    }

    @Test func connectedMacsReportTheirPathAndSignOutClearsThem() async throws {
        let macs = [
            MacDevice(id: "m1", name: "Studio", isOnline: true, ownerUserID: userID),
            MacDevice(id: "m2", name: "Laptop", isOnline: true, ownerUserID: userID),
        ]
        let lan = LinkReading(transport: "wireguard", path: "direct-lan", localCandidate: "host", remoteCandidate: "host",
                              rttMillis: 4, rttP50Millis: 5, echoMillis: 9, echoP50Millis: 10, echoSamples: 12,
                              sendBytesPerSecond: 100, receiveBytesPerSecond: 2_000,
                              proof: LinkProofReading(
                                  inputRoundTrip: .init(millis: 6, p50Millis: 7, samples: 12),
                                  busyRoundTrip: .init(millis: 118, p50Millis: 110, samples: 31),
                                  afterPathChange: .init(millis: 81, p50Millis: 92, samples: 3),
                                  probes: 24, probesLate: 3, probesOnInputLane: 2, probesFailed: 1,
                                  heldUploadBytesPerSecond: 2_267_000, peakSendBytesPerSecond: 2_300_000,
                                  peakReceiveBytesPerSecond: 9_318_000, repairTurnOns: 2, repairRebuilt: 40))
        // A path name this build does not know reads as no path.
        let unknown = LinkReading(transport: "wireguard", path: "carrier-pigeon")
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let live = coordinator(store: store, dialer: ReportingDialer(readings: ["m1": lan, "m2": unknown]), macs: macs)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macConnection["m1"] == .connected && store.macConnection["m2"] == .connected }
        // Nothing is read until a view asks.
        #expect(store.macLinkReport.isEmpty)
        let read = try #require(store.readLinkReports)
        read()
        let report = try #require(store.macLinkReport["m1"])
        #expect(report.path == .directLAN)
        #expect(report.candidates == "host → host")
        #expect(report.rttMillis == 4 && report.echoMillis == 9 && report.echoSamples == 12)
        // What the link measured under load, after a path change and in its checks comes through whole.
        #expect(report.proof == MacLinkReport.Proof(
            inputRoundTrip: .init(millis: 6, p50Millis: 7, samples: 12),
            busyRoundTrip: .init(millis: 118, p50Millis: 110, samples: 31),
            afterPathChange: .init(millis: 81, p50Millis: 92, samples: 3),
            probes: 24, probesLate: 3, probesOnInputLane: 2, probesFailed: 1,
            heldUploadBytesPerSecond: 2_267_000, peakSendBytesPerSecond: 2_300_000,
            peakReceiveBytesPerSecond: 9_318_000, repairTurnOns: 2, repairRebuilt: 40))
        #expect(store.macLinkReport["m2"]?.path == MacLinkReport.Path.none)
        // A link that measured none of it reports none of it.
        #expect(store.macLinkReport["m2"]?.proof == MacLinkReport.Proof())

        live.stop()
        #expect(store.macLinkReport.isEmpty)
        #expect(store.readLinkReports == nil)
    }

    /// A Mac whose link reports nothing (a link without the Rust report) is left out, not shown as no path.
    @Test func aLinkWithoutAReportIsLeftOut() async throws {
        let macs = [MacDevice(id: "m1", name: "Studio", isOnline: true, ownerUserID: userID)]
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let live = coordinator(store: store, dialer: ReportingDialer(readings: [:]), macs: macs)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macConnection["m1"] == .connected }
        // Two steps: `try #require(x)()` crashes the Swift 27.2 type checker (recordArgumentList assertion).
        let read = try #require(store.readLinkReports)
        read()
        #expect(store.macLinkReport.isEmpty)
    }
}
#endif

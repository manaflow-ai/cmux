import CmuxConnectivityTelemetry
@testable import CmuxMobileLive
import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation
import Testing

/// The link's numbers reach `LatencyRecorder` as `link_rtt` and `dial` samples, and a drop that
/// comes back as a `reconnect` time to usable (docs/OBSERVABILITY.md).
@MainActor
@Suite struct LinkLatencyTelemetryTests {
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [TelemetryRecord] = []
        var records: [TelemetryRecord] { lock.withLock { held } }
        func add(_ record: TelemetryRecord) { lock.withLock { held.append(record) } }
    }

    private func recorder() -> (LatencyRecorder, Sink) {
        let sink = Sink()
        let latency = LatencyRecorder(clock: ForegroundClock(), submit: { sink.add($0) }, observesClock: false)
        return (latency, sink)
    }

    private func code(_ record: TelemetryRecord, _ key: String) -> String? {
        if case .code(let value)? = record.fields[key] { return value }
        return nil
    }

    private func number(_ record: TelemetryRecord, _ key: String) -> Double? {
        if case .number(let value)? = record.fields[key] { return value }
        return nil
    }

    private func pollUntil(_ condition: () -> Bool) async throws {
        var deadline = AwakeDeadline(.seconds(10))
        while !condition(), deadline.hasTimeLeft() { try await Task.sleep(for: .milliseconds(5)) } // test: polls until a deadline
    }

    @Test func dialStepsAndTheTotalAreDialSamplesByTransport() throws {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency)
        events.connected([("signaling_open", 120), ("answer_received", 480), ("Data Channel!", 30)], transport: .webRTC)
        latency.flush()

        let records = sink.records
        #expect(records.count == 3)
        #expect(records.allSatisfy { code($0, "surface") == "dial" && code($0, "transport") == "webrtc" })
        #expect(Set(records.compactMap { code($0, "op") }) == ["signaling_open", "answer_received", "data_channel_"])
        let answer = try #require(records.first { code($0, "op") == "answer_received" })
        guard case .histogram(let histogram)? = answer.fields["latency_ms"] else { Issue.record("no histogram"); return }
        #expect(histogram.quantile(0.5) == 500)
    }

    @Test func aWireGuardDialSendsItsHandshakeAsADialSample() throws {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency, team: { true })
        // Marks count from the dial's start: the handshake is response less initiation.
        events.connected([("signaling_open", 100), ("wg_init_sent", 300), ("wg_resp_received", 420)], transport: .wireGuard)
        latency.flush()

        let handshake = try #require(sink.records.first { code($0, "op") == "wg_handshake" })
        #expect(code(handshake, "transport") == "wireguard")
        guard case .histogram(let histogram)? = handshake.fields["latency_ms"] else { Issue.record("no histogram"); return }
        #expect(histogram.quantile(0.5) == 200) // 120 ms falls in the 200 ms bucket
        #expect(LinkConnectivityEvents.handshakeMs([("wg_init_sent", 50)]) == nil)
        #expect(LinkConnectivityEvents.handshakeMs([("wg_resp_received", 10), ("wg_init_sent", 50)]) == nil)
    }

    @Test func outsideTheTeamGateADialSendsNoHandshakeSample() {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency, team: { false })
        events.connected([("signaling_open", 100), ("wg_init_sent", 300), ("wg_resp_received", 420)], transport: .wireGuard)
        latency.flush()
        #expect(!sink.records.contains { code($0, "op") == "wg_handshake" })
        // The steps everyone sends still go.
        #expect(sink.records.contains { code($0, "op") == "wg_init_sent" })
    }

    @Test func aProbeAndAConnectAreLinkRTTSamples() {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency)
        events.linkUp(transport: .wireGuard, path: .turnTLS, rtt: 88)
        events.linkUp(transport: .wireGuard, path: .direct, rtt: nil)
        events.probed(.success(31), transport: .wireGuard, path: .direct)
        events.probed(.success(nil), transport: .wireGuard, path: .direct)
        events.probed(.failure(LinkError(code: "timeout", message: "")), transport: .wireGuard, path: .direct)
        latency.flush()

        let records = sink.records
        let connect = records.first { code($0, "op") == "connect" }
        #expect(connect.flatMap { code($0, "path") } == "turn_tls")
        let probe = records.first { code($0, "op") == "probe" }
        #expect(probe.flatMap { number($0, "ok_count") } == 1)
        #expect(probe.flatMap { number($0, "timeout_count") } == 1)
        #expect(probe.flatMap { code($0, "path") } == "direct")
        // A link that answered by traffic has no round trip to record, and a connect with none neither.
        #expect(records.count == 2)
    }

    @Test func aRoamedStepIsADialSampleWithItsOwnOp() {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency)
        events.roamed([("roam_direct", 12)])
        latency.flush()
        #expect(sink.records.compactMap { code($0, "op") } == ["roam_direct"])
    }

    @Test func aSuccessfulDialRecordsItsTotalAndAFailedOneItsOutcome() async throws {
        let (latency, sink) = recorder()
        let controller = LinkController(transport: .webRTC, dialer: MockDialer(fail: false), latency: latency, accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected }
        controller.send(.target(nil))
        latency.flush()
        let total = try #require(sink.records.first { code($0, "op") == "total" })
        #expect(number(total, "ok_count") == 1)
        #expect(code(total, "transport") == "webrtc")

        let (failLatency, failSink) = recorder()
        let failing = LinkController(transport: .webRTC, dialer: MockDialer(fail: true), latency: failLatency, accessToken: { _ in "t" })
        failing.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        failing.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { failLatency.flush(); return !failSink.records.isEmpty }
        failing.send(.target(nil))
        failLatency.flush()
        let failed = try #require(failSink.records.first { code($0, "op") == "total" })
        // The dial is retried at once, so more than one may have failed by the time the window is read.
        #expect((number(failed, "timeout_count") ?? 0) >= 1)
        #expect(number(failed, "ok_count") == 0)
    }

    @Test func aDropThatComesBackIsAReconnectTimeToUsable() async throws {
        let (latency, sink) = recorder()
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), latency: latency, accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected }
        // A first connect is not a reconnect.
        latency.flush()
        #expect(!sink.records.contains { code($0, "population") == "reconnect" })

        controller.send(.linkDropped(generation: controller.dialGeneration, reason: "stream ended"))
        try await pollUntil { controller.phase.isConnected && controller.dialGeneration > 1 }
        controller.send(.target(nil))
        latency.flush()
        let reconnect = try #require(sink.records.first { code($0, "population") == "reconnect" })
        #expect(code(reconnect, "surface") == "ttu")
        #expect(code(reconnect, "op") == "link")
        #expect(code(reconnect, "transport") == "wireguard")
    }

    @Test func aDeliberateRedialIsNotAReconnect() async throws {
        let (latency, sink) = recorder()
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), latency: latency, accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected }
        controller.send(.transport(.webRTC))
        try await pollUntil { controller.dialGeneration > 1 && controller.phase.isConnected }
        controller.send(.target(nil))
        latency.flush()
        #expect(!sink.records.contains { code($0, "population") == "reconnect" })
    }

    // MARK: What the link measured about itself

    private func histogram(_ record: TelemetryRecord) -> LogHistogram? {
        if case .histogram(let value)? = record.fields["latency_ms"] { return value }
        return nil
    }

    @Test func aPathChangeAndABusyStreamAreLinkRTTSamplesAndAPingGivenUpIsATimeout() throws {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency)
        events.measured(LinkProofSample(busyRoundTripMillis: [110, 98, 480], busyGivenUp: 1,
                                        afterPathChangeMillis: [81], afterPathChangeGivenUp: 2),
                        transport: .wireGuard, path: .httpsRelay)
        latency.flush()

        let records = sink.records
        #expect(records.count == 2, "durations only: nothing was counted, so there is no link_quality record")
        #expect(records.allSatisfy { code($0, "surface") == "link_rtt" && code($0, "transport") == "wireguard" && code($0, "path") == "relay" })
        let busy = try #require(records.first { code($0, "op") == "busy" })
        #expect(number(busy, "ok_count") == 3)
        #expect(number(busy, "timeout_count") == 1)
        #expect(histogram(busy)?.count == 3, "a ping given up is not a round trip")
        let moved = try #require(records.first { code($0, "op") == "path_change" })
        #expect(number(moved, "ok_count") == 1)
        #expect(number(moved, "timeout_count") == 2)
        #expect(number(moved, "count") == 3)
    }

    @Test func whatALinkCountedIsOneLinkQualityRecordThatAddsUpAndKeepsTheLargestPeak() throws {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency)
        events.measured(LinkProofSample(probes: 24, probesLate: 3, probesOnInputLane: 2, heldMillis: 14_800, heldBytes: 32 << 20,
                                        peakSendBytes: 2_300_000, peakReceiveBytes: 96_000, repairTurnOns: 2, repairRebuilt: 40),
                        transport: .wireGuard, path: .turnTLS)
        events.measured(LinkProofSample(probes: 6, heldMillis: 200, heldBytes: 1 << 20, peakSendBytes: 900_000, peakReceiveBytes: 4_000_000,
                                        closed: true, closedBusy: true, closedAfterProbe: false),
                        transport: .wireGuard, path: .turnTLS)
        latency.flush()

        #expect(sink.records.count == 1)
        let record = try #require(sink.records.first)
        #expect(code(record, "surface") == "link_quality")
        #expect(code(record, "op") == "link")
        #expect(code(record, "path") == "turn_tls")
        let expected: [String: Double] = [
            "probe_count": 30, "probe_late_count": 3, "probe_lane_count": 2, "repair_on_count": 2, "repair_rebuilt_count": 40,
            "held_ms": 15_000, "held_bytes": Double(33 << 20), "peak_up_bytes": 2_300_000, "peak_down_bytes": 4_000_000,
            "drop_count": 1, "drop_busy_count": 1,
        ]
        for (key, value) in expected { #expect(number(record, key) == value, "\(key)") }
        // A count of zero is not sent, and counters alone are not samples.
        #expect(number(record, "drop_probe_count") == nil)
        #expect(number(record, "count") == nil)
        #expect(histogram(record) == nil)
    }

    @Test func aLinkThatMeasuredNothingSendsNothing() {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency)
        events.measured(LinkProofSample(), transport: .wireGuard, path: .direct)
        latency.flush()
        #expect(sink.records.isEmpty)
    }

    /// The controller asks the live link where the link already reports something: here its drop,
    /// keyed by the path it had, and counted once.
    @Test func theControllerSendsWhatTheLinkMeasuredWhenItDrops() async throws {
        let (latency, sink) = recorder()
        let dialer = MockDialer(fail: false)
        let controller = LinkController(transport: .wireGuard, dialer: dialer, latency: latency, accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected }
        let link = try #require(controller.link as? MockMacLink)
        link.queueLinkProof(LinkProofSample(afterPathChangeMillis: [5_200], probes: 2, closed: true, closedBusy: true, closedAfterProbe: true))
        await link.close()
        try await pollUntil {
            latency.flush()
            return sink.records.contains { code($0, "surface") == "link_quality" }
        }
        controller.send(.target(nil))
        latency.flush()

        let quality = sink.records.filter { code($0, "surface") == "link_quality" }
        #expect(quality.count == 1)
        #expect(quality.first.flatMap { number($0, "drop_count") } == 1)
        #expect(quality.first.flatMap { number($0, "drop_probe_count") } == 1)
        #expect(quality.first.flatMap { code($0, "path") } == "direct")
        let moved = try #require(sink.records.first { code($0, "op") == "path_change" })
        #expect(histogram(moved)?.count == 1)
    }

    @Test func linkRecordsFitTheCatalog() throws {
        let (latency, sink) = recorder()
        let events = LinkConnectivityEvents(telemetry: ConnectivityTelemetry(), latency: latency)
        for transport in TransportKind.allCases {
            events.connected([("signaling", 5)], transport: transport)
            events.dialTimed(since: latency.now(), outcome: .ok, transport: transport)
            for path in [LinkPathKind.direct, .turn, .turnTLS, .httpsRelay, .noPath] {
                events.linkUp(transport: transport, path: path, rtt: 20)
                events.probed(.success(20), transport: transport, path: path)
                events.reconnected(since: latency.now(), transport: transport, path: path)
                events.measured(LinkProofSample(busyRoundTripMillis: [110], busyGivenUp: 1, afterPathChangeMillis: [81],
                                                afterPathChangeGivenUp: 1, probes: 9, probesLate: 2, probesOnInputLane: 1,
                                                heldMillis: 900, heldBytes: 4_096, peakSendBytes: 70_000, peakReceiveBytes: 80_000,
                                                repairTurnOns: 1, repairRebuilt: 3, closed: true, closedBusy: true, closedAfterProbe: true),
                                transport: transport, path: path)
            }
        }
        latency.flush()
        let catalog = try LatencyCatalog.load()
        #expect(!sink.records.isEmpty)
        for record in sink.records {
            #expect(catalog.violations(record).isEmpty, "\(catalog.violations(record))")
        }
    }
}

/// The `latency_window` catalog (`cmux-next-ios/contract/telemetry/latency_window.json`).
struct LatencyCatalog {
    struct Field: Decodable {
        var type: String
        var values: [String]?
    }
    var fields: [String: Field]

    static func load(file: StaticString = #filePath) throws -> LatencyCatalog {
        // .../cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileLiveTests/<file>
        var url = URL(fileURLWithPath: "\(file)")
        for _ in 0..<4 { url.deleteLastPathComponent() }
        url.append(path: "contract/telemetry/latency_window.json")
        struct File: Decodable { var fields: [String: Field] }
        return LatencyCatalog(fields: try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).fields)
    }

    func violations(_ record: TelemetryRecord) -> [String] {
        var found: [String] = []
        for (key, value) in record.fields {
            guard let field = fields[key] else {
                found.append("unknown key \(key)")
                continue
            }
            switch (field.type, value) {
            case ("code", .code(let code)):
                if let allowed = field.values, !allowed.contains(code) { found.append("\(key)=\(code) not in \(allowed)") }
            case ("number", .number), ("flag", .flag), ("histogram", .histogram):
                break
            default:
                found.append("\(key) has the wrong type for \(field.type)")
            }
        }
        return found
    }
}

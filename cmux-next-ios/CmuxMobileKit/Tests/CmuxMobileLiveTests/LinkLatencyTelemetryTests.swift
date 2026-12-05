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

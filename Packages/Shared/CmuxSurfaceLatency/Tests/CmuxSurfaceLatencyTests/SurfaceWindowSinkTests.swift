import CmuxSurfaceLatency
import CmuxSurfaceLatencyUplink
import CmuxTelemetryUplink
import Foundation
import Testing

private final class Collector: TelemetrySubmitting, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [TelemetryRecord] = []
    var records: [TelemetryRecord] { lock.withLock { kept } }
    func submit(_ record: TelemetryRecord) { lock.withLock { kept.append(record) } }
}

/// The field catalog of `latency_window`, read from the contract folder beside the app.
private struct Catalog {
    let keys: Set<String>
    let values: [String: Set<String>]

    static func load(_ file: String = #filePath) throws -> Catalog {
        var url = URL(fileURLWithPath: file)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.appendPathComponent("cmux-next-ios/contract/telemetry/latency_window.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
        let fields = object["fields"] as? [String: [String: Any]] ?? [:]
        var values: [String: Set<String>] = [:]
        for (key, spec) in fields { if let list = spec["values"] as? [String] { values[key] = Set(list) } }
        return Catalog(keys: Set(fields.keys), values: values)
    }
}

@Suite("Window sink and the latency_window catalog")
struct SurfaceWindowSinkTests {
    private let wifiTurn = LatencyContext(transport: "webrtc", path: "turn", network: "wifi")

    private func make(windowMs: Int = 300_000) -> (SurfaceWindowSink, Collector, FakeClock) {
        let collector = Collector()
        let clock = FakeClock()
        return (SurfaceWindowSink(uplink: collector, windowMs: windowMs, clock: clock.read, wall: { Date(timeIntervalSince1970: 1_800_000_000) }),
                collector, clock)
    }

    @Test("samples of one surface, op and link make one record with a histogram and counts")
    func oneRecord() throws {
        let (sink, collector, _) = make()
        sink.record(surface: .rpc, op: "daemon_ping", ms: 12, outcome: .ok, context: wifiTurn)
        sink.record(surface: .rpc, op: "daemon_ping", ms: 480, outcome: .ok, context: wifiTurn)
        sink.record(surface: .rpc, op: "daemon_ping", ms: 15_000, outcome: .timeout, context: wifiTurn)
        sink.record(surface: .rpc, op: "daemon_split", ms: 20, outcome: .fail, context: wifiTurn)
        sink.flush()
        #expect(collector.records.count == 2)
        let ping = try #require(collector.records.first { $0.fields["op"] == .code("daemon_ping") })
        #expect(ping.kind == .latencyWindow)
        #expect(ping.fields["surface"] == .code("rpc"))
        #expect(ping.fields["transport"] == .code("webrtc"))
        #expect(ping.fields["path"] == .code("turn"))
        #expect(ping.fields["network"] == .code("wifi"))
        #expect(ping.fields["count"] == .number(3))
        #expect(ping.fields["ok_count"] == .number(2))
        #expect(ping.fields["timeout_count"] == .number(1))
        #expect(ping.fields["fail_count"] == .number(0))
        guard case .histogram(let histogram)? = ping.fields["latency_ms"] else { Issue.record("no histogram"); return }
        #expect(histogram.count == 3)
    }

    @Test("a different link context is its own record")
    func contextSplits() {
        let (sink, collector, _) = make()
        sink.record(surface: .rpc, op: "daemon_ping", ms: 5, outcome: .ok, context: wifiTurn)
        sink.record(surface: .rpc, op: "daemon_ping", ms: 5, outcome: .ok, context: LatencyContext(transport: "wireguard", path: "lan"))
        sink.flush()
        #expect(collector.records.count == 2)
    }

    @Test("a context code outside the catalog is written as unknown, never as text")
    func vocabularyIsClosed() throws {
        let (sink, collector, _) = make()
        sink.record(surface: .rpc, op: "daemon_ping", ms: 5, outcome: .ok,
                    context: LatencyContext(transport: "my home wifi", path: "10.0.0.2", network: "Café Wifi"))
        sink.flush()
        let record = try #require(collector.records.first)
        #expect(record.fields["transport"] == .code("unknown"))
        #expect(record.fields["path"] == .code("unknown"))
        #expect(record.fields["network"] == nil)
    }

    @Test("an op that is not a safe code leaves as other")
    func opIsSafeCoded() throws {
        let (sink, collector, _) = make()
        sink.record(surface: .rpc, op: "/Users/me/secret file.txt", ms: 5, outcome: .ok, context: wifiTurn)
        sink.flush()
        #expect(try #require(collector.records.first).fields["op"] == .code("other"))
    }

    @Test("stream ops are the stream kind, and the record says so")
    func streamKind() throws {
        let (sink, collector, _) = make()
        sink.record(surface: .streamStart, op: "simulator", ms: 900, outcome: .ok, context: wifiTurn)
        sink.flush()
        #expect(try #require(collector.records.first).fields["stream_kind"] == .code("simulator"))
    }

    @Test("summaries add counts, keep the newest p50 and the largest queue")
    func summaries() throws {
        let (sink, collector, _) = make()
        sink.recordSummary(SurfaceSummary(surface: .streamQuality, op: "gui", context: wifiTurn, freezeCount: 1, freezeMs: 400,
                                          droppedFrames: 2, decodedFpsP50: 58, bitrateKbpsP50: 1_000))
        sink.recordSummary(SurfaceSummary(surface: .streamQuality, op: "gui", context: wifiTurn, freezeCount: 2, freezeMs: 100,
                                          droppedFrames: 1, decodedFpsP50: 60, bitrateKbpsP50: 1_400))
        sink.recordSummary(SurfaceSummary(surface: .terminalEcho, op: "keystroke", context: wifiTurn, timeoutCount: 2, inputCount: 10,
                                          outputCount: 40, droppedBytes: 5, maxQueueBytes: 100))
        sink.recordSummary(SurfaceSummary(surface: .terminalEcho, op: "keystroke", context: wifiTurn, inputCount: 5, maxQueueBytes: 50))
        sink.flush()
        let quality = try #require(collector.records.first { $0.fields["surface"] == .code("stream_quality") })
        #expect(quality.fields["freeze_count"] == .number(3))
        #expect(quality.fields["freeze_ms"] == .number(500))
        #expect(quality.fields["dropped_frames"] == .number(3))
        #expect(quality.fields["decoded_fps_p50"] == .number(60))
        #expect(quality.fields["bitrate_kbps_p50"] == .number(1_400))
        #expect(quality.fields["latency_ms"] == nil)
        let echo = try #require(collector.records.first { $0.fields["surface"] == .code("terminal_echo") })
        #expect(echo.fields["input_count"] == .number(15))
        #expect(echo.fields["max_queue_bytes"] == .number(100))
        #expect(echo.fields["timeout_count"] == .number(2))
        #expect(echo.fields["count"] == .number(2))
    }

    @Test("a window closes when a sample arrives after it, with the elapsed time")
    func windowCloses() throws {
        let (sink, collector, clock) = make(windowMs: 60_000)
        sink.record(surface: .upload, op: "attachment", ms: 400, outcome: .ok, context: wifiTurn)
        clock.advance(ms: 59_000)
        sink.record(surface: .upload, op: "attachment", ms: 500, outcome: .ok, context: wifiTurn)
        #expect(collector.records.isEmpty)
        clock.advance(ms: 2_000)
        sink.record(surface: .upload, op: "attachment", ms: 600, outcome: .ok, context: wifiTurn)
        let closed = try #require(collector.records.first)
        #expect(closed.windowMs == 61_000)
        #expect(closed.fields["count"] == .number(2))
        sink.flush()
        #expect(collector.records.count == 2)
    }

    @Test("a push opened in the background is tagged app_foreground false")
    func foregroundFlag() throws {
        let (sink, collector, _) = make()
        sink.record(surface: .pushOpen, op: "notification", ms: 3_000, outcome: .ok,
                    context: LatencyContext(transport: "unknown", appForeground: false))
        sink.flush()
        #expect(try #require(collector.records.first).fields["app_foreground"] == .flag(false))
    }

    @Test("a window never holds more than its group limit")
    func groupLimit() {
        let (sink, collector, _) = make()
        for index in 0..<(SurfaceWindowSink.groupLimit + 40) {
            sink.record(surface: .rpc, op: "op_\(index)", ms: 1, outcome: .ok, context: wifiTurn)
        }
        sink.flush()
        #expect(collector.records.count == SurfaceWindowSink.groupLimit)
    }

    @Test("every key and code a record carries is in the latency_window catalog")
    func emittedKeysAreInTheCatalog() throws {
        let catalog = try Catalog.load()
        #expect(catalog.keys.contains("surface"))
        let (sink, collector, _) = make()
        // Every surface, every stream kind, every outcome, every extra counter.
        for surface in LatencySurface.allCases {
            for outcome in LatencyOutcome.allCases {
                sink.record(surface: surface, op: "daemon_ping", ms: 5, outcome: outcome, context: wifiTurn)
            }
            sink.record(surface: surface, op: "gui", ms: 5, outcome: .ok, context: LatencyContext(transport: "tailscale", path: "relay", network: "cellular", appForeground: false))
            sink.recordSummary(SurfaceSummary(
                surface: surface, op: "browser", context: wifiTurn, bytes: 1, timeoutCount: 1, freezeCount: 1, freezeMs: 1,
                droppedFrames: 1, decodedFpsP50: 30, bitrateKbpsP50: 1, inputCount: 1, outputCount: 1, droppedBytes: 1, maxQueueBytes: 1))
        }
        sink.flush()
        #expect(!collector.records.isEmpty)
        for record in collector.records {
            #expect(record.kind == .latencyWindow)
            for (key, field) in record.fields {
                #expect(catalog.keys.contains(key), "key \(key) is not in the catalog")
                if case .code(let code) = field, let allowed = catalog.values[key] {
                    #expect(allowed.contains(code), "\(key)=\(code) is not a catalog value")
                }
            }
        }
        // The catalog lists each of our surfaces.
        for surface in LatencySurface.allCases { #expect(catalog.values["surface"]?.contains(surface.rawValue) == true, "\(surface)") }
        for kind in StreamKind.allCases { #expect(catalog.values["stream_kind"]?.contains(kind.rawValue) == true) }
    }

    @Test("every op the RPC table can return survives safeCode unchanged")
    func rpcOpsAreSafe() {
        for op in RPCCatalog.allOps { #expect(TelemetryRecord.Field.safeCode(op) == .code(op), "\(op)") }
    }
}

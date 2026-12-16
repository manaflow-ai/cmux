import CmuxTelemetryUplink
import Foundation
import Testing
@testable import CmuxMobileModel

/// A finished ``WorkspaceListLoad`` (the shared measurement the Performance page and the fetch
/// benches read) becomes `ttu` samples keyed by the row shape and one `workspace_list_fetch` record
/// (contract/telemetry/workspace_list_fetch.json), rate limited per hour, with no name or id in it.
/// Proof only: 2x the cores of spinning threads while a run of the test is going.
private final class ProofHog: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    init() {
        for _ in 0..<(2 * ProcessInfo.processInfo.activeProcessorCount) {
            Thread { [self] in
                var x = 0.0
                while !lock.withLock({ done }) { for i in 0..<5_000 { x += sin(Double(i)) } }
                if x == .infinity { print(x) }
            }.start()
        }
    }
    func end() { lock.withLock { done = true } }
}

@Suite struct WorkspaceListLoadTelemetryTests {
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [TelemetryRecord] = []
        private var waiting: [@Sendable () -> Void] = []
        var records: [TelemetryRecord] { lock.withLock { held } }
        var fetches: [TelemetryRecord] { records.filter { $0.kind == .workspaceListFetch } }
        func add(_ record: TelemetryRecord) { lock.withLock { held.append(record) } }
        func later(_ work: @escaping @Sendable () -> Void) { lock.withLock { waiting.append(work) } }
        func runLater() { for work in lock.withLock({ () -> [@Sendable () -> Void] in defer { waiting = [] }; return waiting }) { work() } }
    }

    private struct Catalog: Decodable {
        struct Field: Decodable {
            var type: String
            var values: [String]?
            var max: Double?
        }
        var kind: String
        var fields: [String: Field]
    }

    private func catalog() throws -> Catalog {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let path = "contract/telemetry/workspace_list_fetch.json"
        while url.pathComponents.count > 1, !FileManager.default.fileExists(atPath: url.appending(path: path).path) {
            url.deleteLastPathComponent()
        }
        return try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url.appending(path: path)))
    }

    /// The attempt's origin and a clock that moves only when a test moves it: "now" is `ahead` ms
    /// past `start`, for the recorder's `elapsed` and its instants alike, so the time the test takes
    /// to run is in no measured phase.
    private final class Origin: @unchecked Sendable {
        let start = ContinuousClock.now
        var ahead: Double = 0
        var ms: Double { ahead }
        var now: ContinuousClock.Instant { start + .milliseconds(ahead) }
    }

    private func near(_ field: TelemetryRecord.Field?, _ value: Double) -> Bool {
        guard case .number(let got)? = field else { return false }
        return abs(got - value) < 5
    }

    /// A cold load over TURN on cellular: link up at 900 ms, setup sent at 1 s, three slim
    /// compressed pages, first rows at 1.5 s, live at 2.7 s, then `list-personal`.
    private func coldLoad(_ loads: WorkspaceListLoadRecorder, _ t0: ContinuousClock.Instant) {
        loads.noteLink(macID: "m", path: "turn", transport: "wireguard",
                       dialSteps: [("wg_init_sent", 300), ("wg_resp_received", 420)], at: t0 + .milliseconds(900))
        loads.begin(macID: "m", at: t0 + .milliseconds(1_000))
        loads.request(macID: "m", cmd: "setup", sent: t0 + .milliseconds(1_000), firstByte: t0 + .milliseconds(1_300),
                      lastByte: t0 + .milliseconds(1_400), wireBytes: 20_000, bytes: 70_000)
        loads.mark(macID: "m", .firstRows, at: t0 + .milliseconds(1_500))
        for page in 0..<3 {
            let sent = t0 + .milliseconds(1_400 + page * 400)
            loads.request(macID: "m", cmd: "list-workspaces", sent: sent, firstByte: sent + .milliseconds(300),
                          lastByte: sent + .milliseconds(400), wireBytes: 18_000, bytes: 65_000)
        }
        loads.capabilities(macID: "m", ["list-workspaces-slim-v1", "list-workspaces-omit-empty-v1", "list-workspaces-page-v1"])
        loads.mark(macID: "m", .applyStart, at: t0 + .milliseconds(2_600))
        loads.mark(macID: "m", .applyEnd, at: t0 + .milliseconds(2_700))
        loads.mark(macID: "m", .live, at: t0 + .milliseconds(2_700))
        loads.request(macID: "m", cmd: "list-personal", sent: t0 + .milliseconds(2_700), firstByte: nil,
                      lastByte: t0 + .milliseconds(3_200), wireBytes: 5_000, bytes: 5_000)
        loads.finish(macID: "m", outcome: .complete, rows: 2_500, at: t0 + .milliseconds(3_200))
    }

    private func setUp() -> (Sink, Origin, WorkspaceListLoadRecorder, LatencyRecorder, WorkspaceListLoadTelemetry) {
        let sink = Sink()
        let origin = Origin()
        let loads = WorkspaceListLoadRecorder(elapsed: { ("launch", origin.ms) }, network: { "cellular" }, now: { origin.now })
        let latency = LatencyRecorder(clock: ForegroundClock(), submit: { sink.add($0) }, observesClock: false)
        let telemetry = WorkspaceListLoadTelemetry(submit: { sink.add($0) }, latency: latency, later: { _, work in sink.later(work) }, team: { true })
        telemetry.start(loads)
        return (sink, origin, loads, latency, telemetry)
    }

    @Test func anAccountOutsideTheTeamGateSendsNoSampleAndNoRecord() {
        let sink = Sink()
        let origin = Origin()
        let loads = WorkspaceListLoadRecorder(elapsed: { ("launch", origin.ms) }, network: { "cellular" }, now: { origin.now })
        let latency = LatencyRecorder(clock: ForegroundClock(), submit: { sink.add($0) }, observesClock: false)
        let telemetry = WorkspaceListLoadTelemetry(submit: { sink.add($0) }, latency: latency, later: { _, work in sink.later(work) },
                                                   team: { false })
        telemetry.start(loads)
        coldLoad(loads, origin.start)
        loads.begin(macID: "m")
        loads.finish(macID: "m", outcome: .failed, reason: "list")
        latency.flush()
        #expect(sink.records.isEmpty)
        #expect(sink.fetches.isEmpty)
    }

    @Test(arguments: 1...20) func aCompleteLoadSendsItsSamplesAtOnceAndItsRecordWithUpdatingWhenItClears(_ run: Int) throws {
        let hog = ProofHog()
        defer { hog.end() }
        let (sink, origin, loads, latency, _) = setUp()
        coldLoad(loads, origin.start)
        // Held for "Updating…" to go away.
        #expect(sink.fetches.isEmpty)
        latency.flush()
        let ops = Set(sink.records.filter { $0.kind == .latencyWindow }.compactMap { record -> String? in
            if case .code(let op)? = record.fields["op"] { return op }
            return nil
        })
        #expect(ops == ["ws_list_first_slim_z", "ws_list_whole_slim_z"])
        let whole = try #require(sink.records.first { $0.fields["op"] == .code("ws_list_whole_slim_z") })
        #expect(whole.fields["population"] == .code("cold"))
        #expect(whole.fields["path"] == .code("turn"))
        #expect(whole.fields["network"] == .code("cellular"))
        #expect(whole.fields["bytes"] == .number(Double(20_000 + 3 * 18_000 + 5_000)))

        origin.ahead = 3_500
        loads.updatingCleared()
        let record = try #require(sink.fetches.first)
        #expect(sink.fetches.count == 1)
        #expect(record.fields["load"] == .code("cold"))
        #expect(record.fields["attempt"] == .code("launch"))
        #expect(record.fields["outcome"] == .code("complete"))
        #expect(record.fields["rows"] == .number(2_500))
        #expect(record.fields["pages"] == .number(4))
        #expect(record.fields["replies"] == .number(5))
        #expect(record.fields["wire_bytes"] == .number(79_000))
        #expect(record.fields["text_bytes"] == .number(Double(70_000 + 3 * 65_000 + 5_000)))
        #expect(record.fields["deflate"] == .flag(true))
        #expect(record.fields["slim"] == .flag(true))
        #expect(record.fields["paged"] == .flag(true))
        #expect(record.fields["handshake_ms"] == .number(120))
        #expect(near(record.fields["link_up_ms"], 900))
        #expect(near(record.fields["channel_open_ms"], 1_000))
        #expect(record.fields["first_row_ms"] == .number(500))
        #expect(record.fields["whole_ms"] == .number(1_700))
        #expect(record.fields["setup_ms"] == .number(400))
        #expect(record.fields["apply_ms"] == .number(100))
        #expect(record.fields["biggest_phase"] == .code("pages"))
        #expect(near(record.fields["updating_ms"], 2_500))
        // Its wait ending later sends nothing more.
        sink.runLater()
        loads.updatingCleared()
        #expect(sink.fetches.count == 1)
    }

    @Test func aLoadWhoseUpdatingNeverClearsIsSentWhenTheWaitEnds() throws {
        let (sink, origin, loads, _, _) = setUp()
        coldLoad(loads, origin.start)
        #expect(sink.fetches.isEmpty)
        sink.runLater()
        let record = try #require(sink.fetches.first)
        #expect(record.fields["updating_ms"] == nil)
        #expect(record.fields["whole_ms"] == .number(1_700))
    }

    @Test func aFailedLoadIsSentAtOnceWithAFailedSampleAndASafeReason() throws {
        let (sink, _, loads, latency, _) = setUp()
        loads.begin(macID: "m")
        loads.finish(macID: "m", outcome: .failed, reason: "Setup Timed Out!")
        let record = try #require(sink.fetches.first)
        #expect(record.fields["outcome"] == .code("failed"))
        #expect(record.fields["reason_code"] == .code("other"))
        latency.flush()
        let whole = try #require(sink.records.first { $0.fields["op"] == .code("ws_list_whole_full") })
        #expect(whole.fields["fail_count"] == .number(1))
    }

    @Test func everyFieldIsInTheCatalogWithItsTypeAndVocabulary() throws {
        let (sink, origin, loads, _, _) = setUp()
        coldLoad(loads, origin.start)
        origin.ahead = 3_500
        loads.updatingCleared()
        loads.begin(macID: "n")
        loads.finish(macID: "n", outcome: .refused, reason: "pairing")
        let catalog = try catalog()
        #expect(catalog.kind == TelemetryRecord.Kind.workspaceListFetch.rawValue)
        #expect(sink.fetches.count == 2)
        for record in sink.fetches {
            for (key, field) in record.fields {
                let spec = try #require(catalog.fields[key], "\(key) is in the catalog")
                switch field {
                case .number(let value):
                    #expect(spec.type == "number", "\(key)")
                    #expect(value.isFinite && value >= 0, "\(key)")
                    if let max = spec.max { #expect(value <= max, "\(key)") }
                case .flag: #expect(spec.type == "flag", "\(key)")
                case .histogram: Issue.record("\(key): no histogram in this kind")
                case .code(let value):
                    #expect(spec.type == "code", "\(key)")
                    if let values = spec.values { #expect(values.contains(value), "\(key)=\(value)") }
                }
            }
        }
        // Every word the shared type can say is in the catalog.
        let load = try #require(catalog.fields["load"]?.values)
        #expect(Set(load) == Set(WorkspaceListLoad.Kind.allCases.map(\.rawValue)))
        let outcome = try #require(catalog.fields["outcome"]?.values)
        #expect(Set(outcome) == Set(WorkspaceListLoad.Outcome.allCases.filter { $0 != .inProgress }.map(\.rawValue)))
    }

    @Test func recordsAreLimitedPerHourAndSayHowManyWereDropped() {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var held = Date(timeIntervalSince1970: 1_800_000_000)
            var now: Date {
                get { lock.withLock { held } }
                set { lock.withLock { held = newValue } }
            }
        }
        let sink = Sink()
        let clock = Clock()
        let loads = WorkspaceListLoadRecorder(elapsed: { ("launch", 0) }, network: { nil })
        let latency = LatencyRecorder(clock: ForegroundClock(), submit: { _ in }, observesClock: false)
        let telemetry = WorkspaceListLoadTelemetry(submit: { sink.add($0) }, latency: latency, now: { clock.now },
                                                   later: { _, work in sink.later(work) }, team: { true })
        telemetry.start(loads)
        let failOnce = { loads.begin(macID: "m"); loads.finish(macID: "m", outcome: .failed, reason: "list") }
        for _ in 0..<(WorkspaceListLoadTelemetry.recordsPerHour + 5) { failOnce() }
        #expect(sink.fetches.count == WorkspaceListLoadTelemetry.recordsPerHour)
        clock.now = clock.now.addingTimeInterval(3_601)
        failOnce()
        #expect(sink.fetches.count == WorkspaceListLoadTelemetry.recordsPerHour + 1)
        #expect(sink.fetches.last?.fields["dropped_before"] == .number(5))
    }
}

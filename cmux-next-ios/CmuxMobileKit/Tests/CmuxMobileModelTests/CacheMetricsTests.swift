@testable import CmuxMobileModel
import Foundation
import Testing

// `CacheMetrics`: the hit/miss counters and time-to-first-content the cache stores report
// (`ios-cache/v1`, read by NOW). Other suites use the stores in parallel, so checks on
// `CacheMetrics.shared` compare at-least deltas; the registry's own math uses a private instance.

@Suite struct CacheMetricsTests {
    @Test func countsHitsMissesAndRates() throws {
        let metrics = CacheMetrics()
        metrics.hit(.liveSnapshot, .disk)
        metrics.hit(.liveSnapshot, .memory)
        metrics.miss(.liveSnapshot, .absent)
        metrics.wrote(.terminalFrame)
        metrics.writeDropped(.terminalFrame)
        let snapshot = metrics.snapshot()
        #expect(snapshot.schema == "ios-cache/v1")
        #expect(snapshot.stores["live_snapshot"]?.hitsDisk == 1)
        #expect(snapshot.stores["live_snapshot"]?.misses["absent"] == 1)
        #expect(snapshot.hitRate["live_snapshot"] == 2.0 / 3.0)
        #expect(snapshot.hitRate["terminal_frame"] == nil)
        #expect(snapshot.stores["terminal_frame"]?.writesDropped == 1)
        let json = try #require(String(data: metrics.json(), encoding: .utf8))
        #expect(json.contains("\"hits_disk\":1"))
    }

    @Test func ttfcMeasuresFromTheOpenMarkOnce() {
        let metrics = CacheMetrics()
        metrics.markOpen("chat", at: 1_000_000)
        metrics.firstContent("chat", readStarted: 40_000_000, cached: true, at: 51_000_000)
        // No mark left: from the read's start.
        metrics.firstContent("chat", readStarted: 60_000_000, cached: false, at: 62_000_000)
        let ttfc = metrics.snapshot().ttfc["chat"]
        #expect(ttfc?.samples == 2)
        #expect(ttfc?.fromCache == 1)
        #expect(ttfc?.maxMs == 50)
        #expect(ttfc?.p50Ms == 2)
    }

    @Test func percentiles() {
        let sorted = (1...100).map(Double.init)
        #expect(CacheMetrics.percentile(sorted, 0.5) == 50)
        #expect(CacheMetrics.percentile(sorted, 0.95) == 95)
        #expect(CacheMetrics.percentile([], 0.5) == nil)
    }

    @Test func writesTheRecordWhenAsked() throws {
        let metrics = CacheMetrics()
        let out = FileManager.default.temporaryDirectory.appending(path: "cache-metrics-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        #expect(metrics.writeIfRequested(environment: [:]) == nil)
        #expect(metrics.writeIfRequested(environment: ["CMUX_CACHE_METRICS_OUT": out.path]) == out)
        let decoded = try JSONDecoder().decode(CacheMetrics.Snapshot.self, from: Data(contentsOf: out))
        #expect(decoded.schema == CacheMetrics.schema)
    }

    @MainActor @Test func lastKnownListReportsMissThenHit() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "lkl-metrics-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = CacheMetrics.shared.counts(.lastKnownList)
        let store = LastKnownListStore(directory: directory)
        let list = store.list(accountID: "a", screen: "s")
        #expect(list.read([String].self) == nil)
        list.save(["row"])
        store.flush()
        #expect(LastKnownListStore(directory: directory).list(accountID: "a", screen: "s").read([String].self) == ["row"])
        let after = CacheMetrics.shared.counts(.lastKnownList)
        #expect(after.misses["absent", default: 0] >= before.misses["absent", default: 0] + 1)
        #expect(after.hitsDisk >= before.hitsDisk + 1)
        #expect(after.writes >= before.writes + 1)
    }
}

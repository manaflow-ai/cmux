import CCmuxLayoutCacheFFI
import CmuxNextDesign
@testable import CmuxNextControl
import CmuxNextWakeups
import Foundation
import Testing

/// Restart to Update's `LayoutCacheWriter.flushNow(force: true)` (hang b47f440629: its rename held the
/// main thread 2.4 s): main-thread ms before (the encode and the atomic write on main, as `flushNow`
/// did them) and after (`flushNow` gathers the values; the drain writes them on BackgroundWork's files
/// lane and the quit's awaited `flush` waits for it), in one harness. Duress: a near-cap document
/// (48 windows of 64 panes) with every core but one kept busy. The file must hold what `flushNow`
/// gathered even when the windows change (leave the screen) before the write runs.
@MainActor struct LayoutCacheFlushNowOffMainTests {
    final class Box { var document: LayoutCacheDocument; init(_ d: LayoutCacheDocument) { document = d } }

    static func document(_ round: Int) -> LayoutCacheDocument {
        var d = LayoutCacheWriteMainThreadCostTests.document(windows: 48, panes: 64)
        d.buildKey = "round-\(round)"
        return d
    }

    @Test func flushNowWritesOffMainWhatItGathered() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("layout-cache-flushnow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("v1.json").path
        let box = Box(Self.document(0))
        let writer = LayoutCacheWriter(path: path, work: BackgroundWork(label: "test.layout-cache-flushnow"),
                                       restored: { true },
                                       snapshot: { let d = box.document; return { LayoutCacheFFI.json(d) } })
        let spin = LayoutCacheWriteMainThreadCostTests.Spin()
        let busy = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
        for _ in 0..<busy { Thread.detachNewThread { var x: UInt64 = 0; while !spin.stop { x &+= 1 } } }
        defer { spin.stop = true }

        let clock = ContinuousClock()
        var before: [Double] = [], after: [Double] = []
        let scratch = dir.appendingPathComponent("before.json").path
        for round in 1...20 {
            // Before: what flushNow(force: true) ran on the main thread.
            let old = Self.document(round)
            before.append(LayoutCacheWriteMainThreadCostTests.ms(clock.measure {
                var key: UInt64 = 0
                _ = cmux_layout_cache_write_keyed(scratch, LayoutCacheFFI.json(old) ?? "", &key)
            }))
            // After: the same relaunch flush, then the windows change before the write lands.
            box.document = Self.document(round)
            after.append(LayoutCacheWriteMainThreadCostTests.ms(clock.measure { writer.flushNow(force: true) }))
            box.document = Self.document(-round)
            await writer.flush()
            let raw = try #require(cmux_layout_cache_read(path))
            let onDisk = String(cString: raw)
            cmux_layout_cache_string_free(raw)
            #expect(onDisk.contains("\"round-\(round)\""), "round \(round): the file holds what flushNow gathered")
        }
        let b = LayoutCacheWriteMainThreadCostTests.median(before), a = LayoutCacheWriteMainThreadCostTests.median(after)
        print("layout-cache-flushnow-main-ms duress(\(busy) busy cores) windows=48 panes=64 "
              + "before_median_ms=\(String(format: "%.4f", b)) after_median_ms=\(String(format: "%.4f", a)) "
              + "before_max_ms=\(String(format: "%.4f", before.max() ?? 0)) after_max_ms=\(String(format: "%.4f", after.max() ?? 0))")
        #expect(a < b)
    }
}

#if DEBUG
@testable import CmuxNextControl
import CmuxNextCompat
import Darwin
import Foundation
import Testing

/// The hang-file bench: K hangs on the watchdog's real hang path (`reportHang`: every other thread's
/// stack sampled, the file written, rewritten as it ends, symbolicated by the real symbolicator), judged
/// a starvation of unknown cause (the file is written, as every host-load hang's was before) against a
/// host-load starvation (no file). Same process, same threads, one after the other.
///
/// `CMUX_HANG_BENCH_K=200 swift test --filter HangFileHostLoadBench` prints one `HANG_BENCH {json}` line per arm:
/// files, bytes written, symbolications, CPU on the hang queues, and the whole process's CPU over the arm.
struct HangFileHostLoadBenchTests {
    struct Arm: Encodable {
        var arm: String
        var episodes: Int
        var files: Int
        var bytesWritten: Int
        var symbolications: Int
        var hangQueueCPUMs: Double
        var processCPUMs: Double
        var skipped: UInt64
    }

    private static let overloaded = HostLoad(one: 205, five: 172, fifteen: 144, cores: 10)

    static func run(_ name: String, cause: StallCause?, episodes: Int) -> Arm {
        let watchdog = MainThreadWatchdog(configuration: .init(threshold: .milliseconds(50), logStalls: false,
                                                               hangAssertThreshold: nil), uptime: ManualUptime().read)
        let directory = FileManager.default.temporaryDirectory.appending(path: "hang-file-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = HangEpisodeRecorder(directory: directory, maxFiles: episodes + 1)
        watchdog.episodes = recorder
        watchdog.hangVerdictForTesting.withLock { $0 = (.starved, cause) }
        let sampler = ThreadStackSampler(thread: mach_thread_self())
        let startCPU = TaskEventCounts.processCPU() ?? 0
        var lastReport: UInt64?
        for index in 0..<episodes {
            let beat = UInt64(1_000 + index)
            // The stall already ending: its main-thread stack is the stall's own (none here); every other thread is sampled.
            watchdog.endingBeat.store(beat, ordering: .releasing)
            watchdog.stallEvents.withLock { $0 = (beat: beat, counts: TaskEventCounts.current(), memory: nil, host: overloaded) }
            watchdog.reportHang(beat: beat, elapsedNanos: 3_000_000_000, now: UInt64(index + 1) * 10_000_000_000,
                                sampler: sampler, lastReportNanos: &lastReport)
            watchdog.handle(.ended(beat: beat, lastElapsedNanos: 3_500_000_000))
        }
        recorder.drain()
        let cpu = (TaskEventCounts.processCPU() ?? 0) &- startCPU
        let counters = recorder.counters
        return Arm(arm: name, episodes: episodes, files: recorder.entries.count, bytesWritten: counters.bytesWritten,
                   symbolications: counters.symbolications, hangQueueCPUMs: Double(counters.queueCPUNanos) / 1_000_000,
                   processCPUMs: Double(cpu) / 1_000_000, skipped: watchdog.hostLoadHangFilesSkipped)
    }

    @Test func hostLoadStarvationsWriteAndSymbolicateNothing() throws {
        let episodes = ProcessInfo.processInfo.environment["CMUX_HANG_BENCH_K"].flatMap(Int.init) ?? 5
        let before = Self.run("file-per-hang", cause: nil, episodes: episodes)
        let after = Self.run("host-load-skip", cause: .hostLoad, episodes: episodes)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        for arm in [before, after] {
            print("HANG_BENCH " + String(decoding: try encoder.encode(arm), as: UTF8.self))
        }
        #expect(before.files == episodes)
        #expect(before.bytesWritten > 0)
        #expect(before.symbolications == episodes)
        #expect(after.files == 0)
        #expect(after.bytesWritten == 0)
        #expect(after.symbolications == 0)
        #expect(after.hangQueueCPUMs == 0)
        #expect(after.skipped == UInt64(episodes))
    }
}
#endif

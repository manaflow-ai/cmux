public import Foundation
public import Sentry
import CmuxNextCompat

public extension SystemCrashForwarder {
    /// Sends one memory event per macOS jetsam record (`JetsamEvent-*.ips`) that names a process of this build:
    /// the cmux-tui daemon and hosts, acpmux, the Chief host, a Chromium helper. Jetsam kills with SIGKILL, so these
    /// processes leave no crash report and no panic log; the record is the only trace.
    ///
    /// - A kill (`jetsam_kill`): the largest killed cmux process, its jetsam reason, footprint at the kill, lifetime
    ///   peak and uptime; the other cmux processes the record killed go in `other_processes`.
    /// - The record's largest process is a cmux process that lived (`jetsam_largest`): the system ran out of memory
    ///   with cmux holding the most. Once per process id per app run (macOS writes a record every few seconds while
    ///   memory stays short: 13 in 11 minutes on 2026-12-03, each naming one 46 GB `cmux`).
    ///
    /// Processes are matched by the Mach-O UUID of their executable (`MachOUUID.bundleExecutables`): the record
    /// names a process only by its executable's file name, and `cmux` is also the main app and other builds. The
    /// app's own executable is left out: its kill is the run marker's (`PreviousRun`) at the next launch.
    /// Records written before the forwarder first runs, or while reports are off, are never sent.
    ///
    /// - Parameters:
    ///   - directory: The system's report folder (tests pass their own).
    ///   - stateFile: The forwarder's watermark file.
    ///   - bundle: This build's app bundle.
    ///   - mainExecutable: The app's own executable, left out.
    ///   - sends: Crash reports are on this launch.
    ///   - capture: Sends one event (tests pass their own).
    static func jetsam(directory: URL = JetsamEventRecord.standardDirectory, stateFile: URL, bundle: URL, mainExecutable: URL?,
                       sends: Bool, capture: @escaping @Sendable (Event) -> Void = { SentrySDK.capture(event: $0, scope: Scope()) })
        -> SystemCrashForwarder {
        let matcher = JetsamMatcher(bundle: bundle, mainExecutable: mainExecutable)
        return SystemCrashForwarder(directory: directory, stateFile: stateFile, kind: "jetsam record", sends: sends,
                                    maxBytes: JetsamEventRecord.maxReportBytes, capture: capture,
                                    isReport: { $0.hasPrefix(JetsamEventRecord.fileNamePrefix) && $0.hasSuffix(".ips") }) { data in
            switch JetsamEventRecord.contents(of: data) {
            case .incomplete: return .incomplete
            case .other: return .send([])
            case .jetsam(let record):
                let ours = matcher.uuids
                let largest = record.largestLiving(among: ours).flatMap { matcher.firstLargest($0) ? $0 : nil }
                guard let jetsam = JetsamReport(killed: record.killed(among: ours), largest: largest), matcher.admits() else {
                    return .send([])
                }
                return .send([jetsam.report.event()])
            }
        }
    }
}

/// This build's executables and the largest processes already reported, used on the forwarder's queue.
nonisolated final class JetsamMatcher: Sendable {
    private let bundle: URL
    private let mainExecutable: URL?
    private let known = Mutex<Set<String>?>(nil)
    private let reportedLargest = Mutex<Set<Int32>>([])
    /// The memory reporter's bound (4 events, then one per 15 minutes): a long shortage writes a record every few
    /// seconds, and each may kill a new renderer.
    private let limiter = Mutex(MemoryPressureRateLimiter())

    init(bundle: URL, mainExecutable: URL?) {
        self.bundle = bundle
        self.mainExecutable = mainExecutable
    }

    /// The UUIDs of this build's executables but the app's, read at the first record (they never change while the
    /// bundle runs).
    var uuids: Set<String> {
        known.withLock { known in
            if known == nil { known = MachOUUID.bundleExecutables(at: bundle, excluding: mainExecutable) }
            return known ?? []
        }
    }

    /// True while the rate limit lets one more event through.
    func admits(now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> Bool {
        limiter.withLock { $0.admit(nowNanos: now) }
    }

    /// True the first time `process` is reported as the largest this run.
    func firstLargest(_ process: JetsamEventRecord.Process) -> Bool {
        reportedLargest.withLock { $0.insert(process.pid).inserted }
    }
}

/// The one memory event a jetsam record makes: its largest killed cmux process, else its largest living one.
nonisolated struct JetsamReport: Equatable {
    let report: MemoryPressureReport

    init?(killed: [JetsamEventRecord.Process], largest: JetsamEventRecord.Process?) {
        let byFootprint = killed.sorted { $0.footprintMegabytes > $1.footprintMegabytes }
        let others = { (rest: [JetsamEventRecord.Process]) in rest.map { "\($0.name):\($0.footprintMegabytes)" } }
        if let first = byFootprint.first {
            report = MemoryPressureReport(kind: .jetsamKill, footprintMegabytes: first.footprintMegabytes, exit: MemoryExit(
                process: first.name, jetsamReason: first.reason, peakFootprintMegabytes: first.peakFootprintMegabytes,
                uptimeSeconds: first.uptimeSeconds, others: others(Array(byFootprint.dropFirst()) + (largest.map { [$0] } ?? []))))
        } else if let largest {
            report = MemoryPressureReport(kind: .jetsamLargest, footprintMegabytes: largest.footprintMegabytes, exit: MemoryExit(
                process: largest.name, peakFootprintMegabytes: largest.peakFootprintMegabytes, uptimeSeconds: largest.uptimeSeconds))
        } else {
            return nil
        }
    }
}

import AppKit
import CmuxNextControl
import CmuxNextSettings
import CmuxNextWakeups
import Darwin

/// `debug.wakeups`: who wakes this app and how much CPU the app, its
/// Chromium helpers and its cmux-tui daemon (with terminal hosts) use
/// (plans/cmux-next/idle-wakeups.md).
///
/// - `ledger`: every sanctioned primitive's wakeups per owner and reason,
///   with a rate over the last 10 complete seconds.
/// - `frame_schedulers`: each window's display link, its active clients and the links it made, and the app's
///   budgeted scheduler (``MainWorkScheduler``: the control queue, the daemon store drain).
/// - `processes`: cumulative CPU time and wakeups per process (diff two
///   calls for rates; `scripts/cmux-next/bench-idle.py` does), sampled on a
///   ``BackgroundWork`` system lane: every read is a system call (`proc_pid_rusage`,
///   `proc_listpids`, `proc_pidpath`, `KERN_PROCARGS2`), and a diagnostic never
///   runs one on the main thread.
/// - `main_run_loop` (with `run_loop: true`): the main run loop's description (`CFCopyDescription`):
///   every mode's timers with their interval and callout, sources and observers. An idle bench reads
///   the repeating timers from it to name what wakes the main thread outside the ledger.
enum DebugWakeups {
    static func report(_ params: [String: JSONValue], budgeted: FrameScheduler, work: BackgroundWork) async throws -> JSONValue {
        var object = mainActorPart(params, budgeted: budgeted)
        // A cancelled sample throws: an empty list would read as every process gone (bench-idle.py diffs two calls).
        let processes = try await work.run(.bestEffort, mayBlock: .system) { AppProcesses.sample() }
        object["processes"] = .array(processes.map(\.json))
        return .object(object)
    }

    @MainActor
    private static func mainActorPart(_ params: [String: JSONValue], budgeted: FrameScheduler) -> [String: JSONValue] {
        if params["reset"]?.boolValue == true { WakeupLedger.shared.reset() }
        let ledger = WakeupLedger.shared.snapshot()
        let all = FrameScheduler.all + [budgeted]
        let schedulers = all.map { scheduler -> JSONValue in
            [
                "name": .string(scheduler.name),
                "running": .bool(scheduler.isRunning),
                "has_link": .bool(scheduler.hasLink),
                "frames": JSONValue(Int(truncatingIfNeeded: scheduler.frames)),
                "links_made": JSONValue(Int(truncatingIfNeeded: scheduler.linksMade)),
                "active_clients": .array(scheduler.activeClients.map { .string($0) }),
            ]
        }
        var report: [String: JSONValue] = [
            "uptime_s": .number(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9),
            "total_per_second": .number(ledger.reduce(0) { $0 + $1.perSecond }),
            "ledger": .array(ledger.map { entry in
                [
                    "owner": .string(entry.owner), "reason": .string(entry.reason),
                    "count": JSONValue(Int(truncatingIfNeeded: entry.count)),
                    "per_second": .number(entry.perSecond),
                    "seconds_since_last": .number(entry.secondsSinceLast),
                ]
            }),
            "frame_schedulers": .array(schedulers),
            "active_frame_clients": .array(all.flatMap(\.activeClients).map { .string($0) }),
        ]
        if params["run_loop"]?.boolValue == true {
            report["main_run_loop"] = .string(CFCopyDescription(CFRunLoopGetMain()) as String)
        }
        return report
    }
}

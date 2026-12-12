#if os(iOS) && DEBUG
import Darwin
import Foundation

/// What the machine under the bench did to the app, apart from what the app did.
///
/// The bench judges a frame by the main thread's CPU time, which is the app's own work only on
/// a machine that runs it at once and on a fast core. A simulator's host is shared: while it
/// compiles for somebody else, the app's threads wait for a core, or run on an efficiency core
/// at a third of the speed, and the same work reads two or three times as long (2026-12-10: one
/// commit's first status-bar tap read 12 ms in its longest frame on a quiet host and 66 ms on
/// one running three builds, with frames 134 ms apart that held 35 ms of main thread).
///
/// The kernel keeps both figures for the process (`proc_pid_rusage`): how long its threads were
/// runnable (running, or ready to run with no core to run on; less their CPU time, that is the
/// wait), and how much of their CPU time was on a performance core. Read each frame, they say
/// which frames the host disturbed.
enum ChiefBenchHostLoad {
    struct Reading: Equatable {
        /// The process's threads were runnable, running or not, in all (seconds).
        var runnable: Double
        /// Their CPU time, and the part of it on performance cores (seconds).
        var cpu: Double
        var performance: Double
    }

    /// A stretch between two readings.
    struct Span: Equatable {
        /// Its threads were ready to run and had no core (ms, all threads together).
        var waitingMs: Double
        /// The share of the stretch's CPU time that ran on performance cores (0 to 1), nil when
        /// the stretch used under `leastCPUMs` (too little to say) or the machine has no such
        /// figure.
        var performanceShare: Double?

        static let leastCPUMs = 1.0

        /// The host kept the app off a core for at least `waitMs`, or ran it mostly on
        /// efficiency cores.
        func isBusy(waitMs: Double = ChiefBenchHostLoad.busyWaitMs, share: Double = ChiefBenchHostLoad.busyPerformanceShare) -> Bool {
            waitingMs >= waitMs || (performanceShare ?? 1) < share
        }
    }

    /// A frame whose threads waited this long for a core was the host's (ms).
    static let busyWaitMs = 2.0
    /// And one that ran less than this share of its CPU time on performance cores.
    static let busyPerformanceShare = 0.8

    static func span(from start: Reading, to end: Reading) -> Span {
        let cpu = max(0, end.cpu - start.cpu), performance = max(0, end.performance - start.performance)
        let known = end.performance > 0 && cpu * 1000 >= Span.leastCPUMs
        return Span(waitingMs: max(0, end.runnable - start.runnable - cpu) * 1000, performanceShare: known ? min(1, performance / cpu) : nil)
    }

    /// The process's figures now, or nil where the kernel gives none.
    static func read() -> Reading? {
        guard let usage else { return nil }
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { usage(getpid(), RUSAGE_INFO_V6, $0) }
        }
        guard result == 0 else { return nil }
        return Reading(runnable: seconds(info.ri_runnable_time), cpu: seconds(info.ri_user_time &+ info.ri_system_time),
                       performance: seconds(info.ri_user_ptime &+ info.ri_system_ptime))
    }

    private typealias Usage = @convention(c) (Int32, Int32, UnsafeMutablePointer<rusage_info_t?>) -> Int32

    /// `proc_pid_rusage`, which the iOS SDK's headers leave out: looked up by name, so a system
    /// without it reads as "no figure".
    private static let usage: Usage? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_pid_rusage") else { return nil }
        return unsafeBitCast(symbol, to: Usage.self)
    }()

    /// The kernel counts these times in its own ticks.
    private static let secondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return base.denom == 0 ? 1e-9 : Double(base.numer) / Double(base.denom) / 1e9
    }()

    private static func seconds(_ ticks: UInt64) -> Double { Double(ticks) * secondsPerTick }
}
#endif

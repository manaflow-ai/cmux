#if canImport(Darwin)
package import Darwin
#else
package import Glibc
#endif
package import Foundation
#if canImport(os)
import os
#endif

/// How many file descriptors this process holds open, and how many of them are pipes: its own
/// `/dev/fd` listed once, a few microseconds for a few hundred descriptors.
///
/// NIGHTLY held about 2,000 open pipes, 452 of them full at 64 KB, when its main thread waited
/// 391 s in a pipe write (2026-11-09, cmuxterm-hq#8747): the kernel's pipe memory was used up and
/// nothing had watched the count. Hang and stall reports carry it now, and ``noteBudget(_:gate:)`` logs
/// a fault while the pipe count is over ``pipeBudget`` (never refusing anything), rate-limited so a
/// steady count cannot flood the unified log (``FaultGate``).
package struct OpenDescriptors: Sendable, Equatable {
    /// Every open descriptor.
    package var total: Int
    /// The pipes among them (`S_IFIFO`).
    package var pipes: Int

    package init(total: Int, pipes: Int) {
        self.total = total
        self.pipes = pipes
    }

    /// This process's count now; nil when `/dev/fd` cannot be listed. Reads this process's own
    /// descriptor table only (`/dev/fd`, one `fstat` each): no other process is looked at.
    package static func current() -> OpenDescriptors? {
        guard let directory = opendir("/dev/fd") else { return nil }
        defer { closedir(directory) }
        // The listing's own descriptor is not counted.
        let own = dirfd(directory)
        var total = 0, pipes = 0
        while let entry = readdir(directory) {
            #if canImport(Darwin)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            #else
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            #endif
            guard let fd = Int32(name), fd != own else { continue }
            var info = stat()
            guard fstat(fd, &info) == 0 else { continue }
            total += 1
            #if canImport(Darwin)
            if info.st_mode & S_IFMT == S_IFIFO { pipes += 1 }
            #else
            if info.st_mode & 0o170000 == 0o010000 { pipes += 1 } // S_IFMT, S_IFIFO
            #endif
        }
        return OpenDescriptors(total: total, pipes: pipes)
    }

    /// The pipe count past which ``noteBudget(_:gate:)`` logs a fault. A healthy app holds a few dozen
    /// (each live helper child two or three); 2,000 was the leak.
    package static let pipeBudget = 1_000
    /// The descriptor count past which ``noteBudget(_:gate:)`` logs a fault.
    package static let totalBudget = 4_000

    #if canImport(os)
    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "descriptors")
    #endif

    /// Logs a fault when `count` (``current()`` by default) passes a budget. Returns whether it is
    /// over. Never refuses anything: the count is what a leak hunt needs.
    ///
    /// While the app stays over, the fault is logged only when the count grew (``FaultGate``): every
    /// child launch calls this, and Leo's NIGHTLY, held at about 1,660 descriptors and 1,090 pipes,
    /// logged this fault several times a second, until macOS quarantined the whole app's log
    /// ("QUARANTINED DUE TO HIGH LOGGING VOLUME", 2026-11-29 23:20:32Z): for the next hour no app line
    /// was kept at all, not even the app.health reload that refreshed a chat he was reading (Leo,
    /// 2026-11-29: "every now and then the entire chat re-renders. ... we can't be having these weird
    /// intermittent refreshes"). The trail a leak hunt reads stays: the first crossing, each new high
    /// (``FaultGate/growth`` more than the last line), and the count once a minute while it holds.
    @discardableResult
    package static func noteBudget(_ count: OpenDescriptors? = current(), gate: FaultGate = .shared) -> Bool {
        guard let count else { return false }
        let isOver = count.pipes > pipeBudget || count.total > totalBudget
        guard let suppressed = gate.admit(isOver ? count : nil) else { return isOver }
        let quiet = suppressed > 0 ? " (\(suppressed) more over-budget counts since the last line)" : ""
        #if canImport(os)
        log.fault("open descriptors over budget: \(count.total) open, \(count.pipes) pipes (budget \(totalBudget) and \(pipeBudget) pipes)\(quiet, privacy: .public)")
        #else
        FileHandle.standardError.write(Data("open descriptors over budget: \(count.total) open, \(count.pipes) pipes\(quiet)\n".utf8))
        #endif
        return isOver
    }

    /// Which over-budget counts ``noteBudget(_:gate:)`` logs: the first one, one that grew by ``growth`` past the last logged count (pipes or total), and one ``interval``
    /// after the last line while the count holds. The rest are counted and named in the next line.
    package final class FaultGate: Sendable {
        package static let shared = FaultGate()
        /// Growth past the last logged count that logs at once.
        package static let growth = 50
        package let interval: Duration
        private let now: @Sendable () -> ContinuousClock.Instant
        private let state = Mutex<(last: OpenDescriptors?, at: ContinuousClock.Instant?, suppressed: Int)>((nil, nil, 0))

        package init(interval: Duration = .seconds(60), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
            self.interval = interval
            self.now = now
        }

        /// `over`: the count when over budget, nil when under. Returns nil when the count is not
        /// logged, else how many over-budget counts were not logged before it. Dropping under budget
        /// forgets the last count but not the last line's time: a count flapping across the budget
        /// (each child opens and closes a few pipes) logs once per interval, not once per crossing.
        package func admit(_ over: OpenDescriptors?) -> Int? {
            let time = now()
            return state.withLock { state in
                guard let over else {
                    state.last = nil
                    return nil
                }
                if let at = state.at, time - at < interval {
                    let grew = state.last.map { over.pipes >= $0.pipes + Self.growth || over.total >= $0.total + Self.growth } ?? false
                    if !grew {
                        state.suppressed += 1
                        return nil
                    }
                }
                let suppressed = state.suppressed
                state = (over, time, 0)
                return suppressed
            }
        }
    }

    /// ``noteBudget(_:gate:)`` on the shared utility queue, never the caller's thread: each child launch
    /// calls this, so a leak shows up in the log the moment it passes the bound. `launching`: the child
    /// about to start, counted in ``ChildLaunches`` (`children.launches`, the perf gate's idle row).
    package static func noteBudgetSoon(launching process: Process? = nil) {
        if let process { ChildLaunches.shared.note(process) }
        DispatchQueue.global(qos: .utility).async { noteBudget() }
    }
}

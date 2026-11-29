#if canImport(Darwin)
package import Darwin
#else
package import Glibc
#endif
import Foundation
#if canImport(os)
import os
#endif

/// How many file descriptors this process holds open, and how many of them are pipes: its own
/// `/dev/fd` listed once, a few microseconds for a few hundred descriptors.
///
/// NIGHTLY held about 2,000 open pipes, 452 of them full at 64 KB, when its main thread waited
/// 391 s in a pipe write (2026-11-09, cmuxterm-hq#8747): the kernel's pipe memory was used up and
/// nothing had watched the count. Hang and stall reports carry it now, and ``noteBudget(_:)`` logs
/// a fault while the pipe count is over ``pipeBudget`` (never refusing anything).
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

    /// The pipe count past which ``noteBudget(_:)`` logs a fault. A healthy app holds a few dozen
    /// (each live helper child two or three); 2,000 was the leak.
    package static let pipeBudget = 1_000
    /// The descriptor count past which ``noteBudget(_:)`` logs a fault.
    package static let totalBudget = 4_000

    #if canImport(os)
    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "descriptors")
    #endif

    /// Logs a fault when `count` (``current()`` by default) passes a budget. Returns whether it is
    /// over. Never refuses anything: the count is what a leak hunt needs. No state of its own:
    /// ``noteBudgetSoon()`` paces the child-launch calls to at most one a second, which still leaves
    /// a leak hunt its trail.
    @discardableResult
    package static func noteBudget(_ count: OpenDescriptors? = current()) -> Bool {
        guard let count else { return false }
        let isOver = count.pipes > pipeBudget || count.total > totalBudget
        if isOver {
            #if canImport(os)
            log.fault("open descriptors over budget: \(count.total) open, \(count.pipes) pipes (budget \(totalBudget) and \(pipeBudget) pipes)")
            #else
            FileHandle.standardError.write(Data("open descriptors over budget: \(count.total) open, \(count.pipes) pipes\n".utf8))
            #endif
        }
        return isOver
    }

    /// The shortest time between two ``noteBudgetSoon()`` scans: 1 s.
    package static let soonInterval: UInt64 = 1_000_000_000

    private struct Soon {
        var pending = false
        var lastScan: UInt64?
        var scans = 0
    }

    private static let soon = Mutex(Soon())

    /// ``noteBudget(_:)`` on the shared utility queue, never the caller's thread: each child launch
    /// calls this, so a leak shows up in the log within a second of passing the bound. One scan at a
    /// time and at most one per ``soonInterval``: a scan is one `fstat` per open descriptor (about
    /// 2,000 in a busy NIGHTLY) and a fault each time it is over, and an app launching a few children
    /// a second paid both on every launch. A launch inside the interval is covered by the next one.
    package static func noteBudgetSoon() {
        let now = DispatchTime.now().uptimeNanoseconds
        let start = soon.withLock { state -> Bool in
            if state.pending { return false }
            if let last = state.lastScan, now &- last < soonInterval { return false }
            state.pending = true
            return true
        }
        guard start else { return }
        DispatchQueue.global(qos: .utility).async {
            noteBudget()
            let done = DispatchTime.now().uptimeNanoseconds
            soon.withLock { state in
                state.pending = false
                state.lastScan = done
                state.scans += 1
            }
        }
    }

    /// How many scans ``noteBudgetSoon()`` has run in this process (a test's count).
    package static var soonScans: Int { soon.withLock { $0.scans } }
}

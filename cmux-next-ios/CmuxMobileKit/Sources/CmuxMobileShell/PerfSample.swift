// DEBUG and Demo builds only: the performance monitor's readings (Settings > Developer > Performance).
#if DEBUG
import Darwin
import Foundation
import os

/// One second of the app, as the performance monitor read it. Plain values, JSON for the dashboard.
struct PerfSample: Codable, Equatable, Sendable {
    /// The sample's number (1, 2, ...): the dashboard asks for the ones after the last it has.
    var seq = 0
    /// Seconds since 1970.
    var t: Double = 0
    /// The process's CPU, as a percent of one core (all threads), and the main thread's alone.
    var cpu: Double = 0
    var cpuMain: Double = 0
    /// Memory as Xcode's gauge shows it (`phys_footprint`), and what the process may still take
    /// before iOS ends it (`os_proc_available_memory`), in MB.
    var memMB: Double = 0
    var availMB: Double = 0
    /// Of the footprint, what the app's own allocations hold (malloc, in use), in MB: the rest is
    /// mostly what is drawn (layers, images, the GPU's share) and the app's code and tables.
    var heapMB: Double = 0
    /// Frames the main thread drew this second, the time past one frame of every late frame
    /// (ms per second), the longest frame (ms), and frames over 1.5 frames long.
    var fps: Double = 0
    var hitchMs: Double = 0
    var worstFrameMs: Double = 0
    var lateFrames = 0
    /// Main run-loop turns over 25 ms, and their total.
    var stalls = 0
    var stallMs: Double = 0
    /// 0 nominal, 1 fair, 2 serious, 3 critical.
    var thermal = 0
    /// Workspaces in the store, and rows the Workspaces list holds.
    var rows = 0
    var listRows = 0
    /// The list's window of pages: the place of its first workspace and how many it holds at
    /// most (0: no paging). How far the list is scrolled (in screens from the window's top), and
    /// the views the list holds (cells in use and kept for reuse).
    var listFrom = 0
    var listLimit = 0
    var listScreens: Double = 0
    var listViews = 0
    /// Of those views: cells kept for reuse (they draw no row), cells that still draw a row but
    /// are hidden or outside the list's bounds (a live apply moved their rows off the screen),
    /// and views that are not cells.
    var listHidden = 0
    var listOff = 0
    var listOther = 0
    /// The Macs' own rows, kept for their changes (`WorkspaceRawRows`): how many are held in
    /// memory, how many wait on disk, the files' size (KB), and rows read back from disk this second.
    var rawRows = 0
    var diskRows = 0
    var diskReads = 0
    /// Disk, this second: rows written to the rows' files, the time spent reading rows back and
    /// writing them (ms, off the main thread), and the slowest single read (ms). The files' size
    /// (MB). The launch cache of the Workspaces list (`LiveSnapshotStore`): its saves this second,
    /// the time they took (ms, off the main thread), what they wrote (KB) and its size (MB).
    var diskWrites = 0
    var diskReadMs: Double = 0
    var diskWriteMs: Double = 0
    var diskSlowestReadMs: Double = 0
    var diskMB: Double = 0
    var cacheSaves = 0
    var cacheSaveMs: Double = 0
    var cacheWrittenKB: Double = 0
    var cacheMB: Double = 0
    /// Rows the launch cache's saves wrote this second (changed rows only), and rows they only moved.
    var cacheRows = 0
    var cacheMoved = 0
    /// The workspaces' tabs, panes and screens (`WorkspacePayloads`): how many workspaces hold
    /// theirs in memory, how many only on disk, the database's size (MB); and this second: read
    /// back where asked for (a caller waited), read back ahead of the need, written out, the time
    /// callers waited (ms) and the slowest single wait (ms).
    var contentRows = 0
    var contentDiskRows = 0
    var contentMB: Double = 0
    var contentReads = 0
    var contentPrepared = 0
    var contentWrites = 0
    var contentReadMs: Double = 0
    var contentSlowestReadMs: Double = 0
    /// The Workspaces list this second: apply passes, their main-thread ms (sum, max), cells filled,
    /// heights measured by SwiftUI, inbox and list-model builds (whole, patched), row bodies run.
    var applies = 0
    var applyMs: Double = 0
    var applyMaxMs: Double = 0
    var cells = 0
    var measures = 0
    var inboxWhole = 0
    /// A change on trial (`PerfTrial`) checked against the code it replaces, and the checks whose
    /// results differed.
    var trialChecked = 0
    var trialMismatch = 0
    var inboxPatch = 0
    var modelWhole = 0
    var modelPatch = 0
    var rowBodies = 0
    /// Frames in which the row being read moved without the finger (over 0.5 pt), and the most.
    var shifts = 0
    var maxShift: Double = 0
    /// Times a scroll reached the end of the rows the list held before the next page came, and
    /// times the list changed its pages.
    var walls = 0
    var pages = 0
    /// Structure changes that waited for a fast scroll to slow (`ListMotion`).
    var holds = 0
    /// Whether the list was on screen, and the share of the second it moved (dragged or coasting).
    var listShown = false
    var moving: Double = 0
    /// The stress bench in progress ("" for none), and its store writes and how long one waited
    /// for the list's apply (p95 ms).
    var bench = ""
    var writes = 0
    var writeToApplyP95: Double = 0
    /// The bench Mac's events that wait for the phone to read them (bounded: a title waiting is
    /// dropped for a newer one of its terminal).
    var backlog = 0
}

/// Something the monitor saw at one moment: a stall, a layout shift, a bench starting or ending.
/// The main thread's holds of one cause, added up (`PerfStallSampler.cause`): the holds it had a
/// part in, its share of their time, and the most it took of one.
struct PerfCause: Codable, Equatable, Sendable {
    var cause: String
    var count = 0
    var totalMs: Double = 0
    /// Of `totalMs`, what the main thread itself ran: the rest it waited (another process, the
    /// disk, a lock, a core). A busy host makes the wait longer and leaves this as it is.
    var cpuMs: Double = 0
    var maxMs: Double = 0
    /// The stack of its longest part of a hold, innermost first.
    var stack = ""
}

struct PerfEvent: Codable, Equatable, Sendable {
    var seq = 0
    var t: Double = 0
    /// `stall`, `shift`, `bench`, `memory`.
    var kind: String
    /// ms for a stall, pt for a shift.
    var value: Double = 0
    var detail: String
}

/// Reads the process's CPU time and memory from the kernel. Cheap enough for once a second
/// (three calls, no thread list).
struct PerfReader {
    private var lastWall: TimeInterval?
    private var lastProcess: Double = 0
    private var lastMain: Double = 0
    private let mainThread: thread_act_t

    /// Call on the main thread: it is the thread whose own CPU time is read.
    init() {
        mainThread = pthread_mach_thread_np(pthread_self())
    }

    /// The process's and the main thread's CPU since the last call, as a percent of one core.
    mutating func cpu(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (process: Double, main: Double) {
        let process = Self.processSeconds()
        let main = Self.threadSeconds(mainThread)
        defer {
            lastWall = now
            lastProcess = process
            lastMain = main
        }
        guard let lastWall, now > lastWall else { return (0, 0) }
        let wall = now - lastWall
        return (max(0, process - lastProcess) / wall * 100, max(0, main - lastMain) / wall * 100)
    }

    /// CPU seconds the process has used (user and system, every thread, ended ones too).
    static func processSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func seconds(_ time: timeval) -> Double {
        Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
    }

    /// CPU seconds one thread has used.
    static func threadSeconds(_ thread: thread_act_t) -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
    }

    /// The process's memory footprint, in MB.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }

    /// What the app's own allocations hold: every malloc zone's bytes in use, in MB.
    static func heapMB() -> Double {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Double(stats.size_in_use) / 1_048_576
    }

    /// What the process may still allocate before iOS ends it, in MB (0 on a simulator).
    static func availableMB() -> Double {
        Double(os_proc_available_memory()) / 1_048_576
    }

    static func thermal() -> Int {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: 0
        case .fair: 1
        case .serious: 2
        case .critical: 3
        @unknown default: 0
        }
    }
}

/// The frames the main thread drew in the second so far: fed once a display frame.
struct PerfFrames {
    private(set) var frames = 0
    private(set) var hitchMs: Double = 0
    private(set) var worstMs: Double = 0
    private(set) var late = 0
    private var last: CFTimeInterval?

    /// One frame at `timestamp`, `expected` seconds after the one before when nothing is late.
    mutating func frame(timestamp: CFTimeInterval, expected: CFTimeInterval) {
        defer { last = timestamp }
        frames += 1
        guard let last, expected > 0 else { return }
        let interval = timestamp - last
        // A gap of seconds is the app in the background, not a frame.
        guard interval > 0, interval < 5 else { return }
        worstMs = max(worstMs, interval * 1000)
        if interval > 1.5 * expected {
            late += 1
            hitchMs += (interval - expected) * 1000
        }
    }

    /// The second's counts, then zero (the last frame's time stays: the next interval is real).
    mutating func take() -> (frames: Int, hitchMs: Double, worstMs: Double, late: Int) {
        defer { frames = 0; hitchMs = 0; worstMs = 0; late = 0 }
        return (frames, hitchMs, worstMs, late)
    }

    /// The app left the foreground: the next frame starts a new interval.
    mutating func pause() { last = nil }
}
#endif

#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxMetalListCore
import CmuxNextWakeups
import Darwin
import QuartzCore

/// The list bench's clock and frame meter: a client of the list window's `FrameScheduler` (the display link the
/// list's own springs and autoscroll tick on), so the driver's steps run once per display refresh of the screen the
/// list is on, and each refresh's numbers are taken where a person sees them. No stall ticks: only real refreshes.
///
/// - Interval: between the display-link ticks the main thread ran (`timestamp`). A tick runs only when the main thread
///   is free at that refresh, so a frame the list's work held past its refresh shows as a long interval. This is the
///   Metal transcript's `drawn` source (`FrameStats`), which it used on the same 120 Hz virtual display, whose
///   drawables report no present time: the old and the Metal list compare on one clock.
/// - Main-thread CPU: the main thread's own CPU (`thread_info` user + system) between two ticks: the frame's work. The
///   meter's own reads (the blank check) are taken out.
/// - Blank: at each tick, the list's visible row slots with no drawn row (``ListBenchSubject/blankSlots()``), read
///   after the previous frame's work committed: what that frame showed.
@MainActor
final class ListBenchFrames {
    struct Summary {
        var frames = 0
        var p50 = 0.0, p95 = 0.0, p99 = 0.0, max = 0.0
        var over8ms = 0, over16ms = 0, hitches = 0
        var hitchRatioMsPerS = 0.0
        var cpuP50 = 0.0, cpuP95 = 0.0, cpuP99 = 0.0, cpuMax = 0.0
        /// The main thread's time over every frame, and the frames it took more than 16 ms in: a percentile alone
        /// does not tell a change done in one heavy frame from the same work spread over two (n5000 pin, r17: Metal
        /// CPU p95 42 ms against 32, with fewer frames over 16 ms and a lower p99).
        var cpuTotalMs = 0.0, cpuOver16 = 0
        /// The main thread's mean time in the frame each timed action ran in and the frames after it (index 0 is the
        /// action's own frame), and the heaviest action frame: whether a change's work lands in one frame or spreads
        /// over the next ones (`markAction`).
        var actionCpu: [Double] = [], actionCpuMax = 0.0
        var blankFrames = 0
        var refreshMs = 0.0
    }

    private let view: NSView
    private lazy var client = FrameClient(owner: "list-bench", isAnimation: false, receivesStallTicks: false,
                                          scheduler: { [weak view] in view.map(FrameScheduler.forView) ?? .app }) { [weak self] tick in
        self?.tick(tick)
        return true
    }
    private var step: ((_ elapsed: Double, _ timestamp: CFTimeInterval) -> Bool)?
    private var finished: CheckedContinuation<Void, Never>?
    private var stepStart: CFTimeInterval?
    private var lastTimestamp: CFTimeInterval?
    private var lastCPU: UInt64?
    private var recording = false
    private var intervals: [Double] = []
    private var cpu: [Double] = []
    /// The index in `cpu` of each timed action's frame (`markAction`).
    private var actionFrames: [Int] = []
    private var blankFrames = 0
    /// The refresh interval the link reports (`targetTimestamp - timestamp`), seconds.
    private(set) var refresh: Double = 1.0 / 120.0
    /// Read each tick while recording: the visible slots with no row (0 when the subject draws every visible row).
    var blankCheck: (() -> Int)?
    /// Read each tick while recording until it first holds (the meter's time, not the frame's): `open`'s rows shown.
    var readyCheck: (() -> Bool)?
    /// The target display time of the first recorded tick at which `readyCheck` held: the frame that showed it.
    private(set) var firstReady: CFTimeInterval?

    init(view: NSView) {
        self.view = view
    }

    func start() {
        client.activate()
    }

    func stop() {
        client.deactivate()
        lastTimestamp = nil
    }

    /// Runs `step` once per tick (elapsed seconds since the first tick it ran on, and the tick's timestamp) until it
    /// returns false.
    func drive(_ step: @escaping (_ elapsed: Double, _ timestamp: CFTimeInterval) -> Bool) async {
        start()
        await withCheckedContinuation { continuation in
            self.stepStart = nil
            self.step = step
            self.finished = continuation
        }
    }

    /// Lets `seconds` of frames pass.
    func idle(_ seconds: Double) async {
        await drive { elapsed, _ in elapsed < seconds }
    }

    func beginRecording() {
        intervals.removeAll(keepingCapacity: true)
        cpu.removeAll(keepingCapacity: true)
        actionFrames.removeAll(keepingCapacity: true)
        blankFrames = 0
        firstReady = nil
        // The last tick's timestamp stays: work done before the next tick (a load, a lift) is that tick's interval.
        lastCPU = Self.mainThreadCPUNanos()
        recording = true
    }

    func endRecording() -> Summary {
        recording = false
        let refreshMs = refresh * 1000
        var hitches = 0
        var hitchMs = 0.0
        for interval in intervals where interval > refreshMs * 1.5 {
            hitches += 1
            hitchMs += interval - refreshMs
        }
        let seconds = intervals.reduce(0, +) / 1000
        return Summary(
            frames: intervals.count,
            p50: Self.percentile(intervals, 0.5), p95: Self.percentile(intervals, 0.95),
            p99: Self.percentile(intervals, 0.99), max: intervals.max() ?? 0,
            // The baseline thresholds (reports/metal-transcript/baseline-mac.md, FrameStats).
            over8ms: intervals.filter { $0 > 8.83 }.count, over16ms: intervals.filter { $0 > 17.2 }.count,
            hitches: hitches, hitchRatioMsPerS: seconds > 0 ? hitchMs / seconds : 0,
            cpuP50: Self.percentile(cpu, 0.5), cpuP95: Self.percentile(cpu, 0.95),
            cpuP99: Self.percentile(cpu, 0.99), cpuMax: cpu.max() ?? 0,
            cpuTotalMs: cpu.reduce(0, +), cpuOver16: cpu.filter { $0 > 16 }.count,
            actionCpu: Self.afterActions(cpu, actionFrames, frames: 4),
            actionCpuMax: actionFrames.compactMap { $0 < cpu.count ? cpu[$0] : nil }.max() ?? 0,
            blankFrames: blankFrames, refreshMs: refreshMs)
    }

    private func tick(_ tick: FrameTick) {
        let now = tick.timestamp
        if let interval = tick.refreshInterval, interval > 0 { refresh = interval }
        if recording {
            let cpuNow = Self.mainThreadCPUNanos()
            if let lastTimestamp { intervals.append((now - lastTimestamp) * 1000) }
            if let lastCPU, let cpuNow { cpu.append(Double(cpuNow &- lastCPU) / 1_000_000) }
            if let blankCheck {
                if blankCheck() > 0 { blankFrames += 1 }
            }
            if firstReady == nil, let readyCheck, readyCheck() { firstReady = tick.targetTimestamp }
            // The check is the meter's work, not the frame's: the next frame's CPU starts after it.
            lastCPU = Self.mainThreadCPUNanos()
        }
        lastTimestamp = now
        guard let step else { return }
        let start = stepStart ?? now
        stepStart = start
        if !step(now - start, now) {
            self.step = nil
            let finished = self.finished
            self.finished = nil
            finished?.resume()
        }
    }

    /// An action runs in this tick's step, after the meter: its work is in the CPU the next tick measures.
    func markAction() {
        if recording { actionFrames.append(cpu.count) }
    }

    /// The mean of `cpu` at each offset 0 ..< `frames` from the action frames, over the actions that have that frame.
    static func afterActions(_ cpu: [Double], _ actions: [Int], frames: Int) -> [Double] {
        guard !actions.isEmpty else { return [] }
        return (0..<frames).map { offset in
            let values = actions.compactMap { $0 + offset < cpu.count ? cpu[$0 + offset] : nil }
            return values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
        }
    }

    /// The main thread's CPU time (user + system), nanoseconds. Called on the main thread only.
    static func mainThreadCPUNanos() -> UInt64? {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
        let port = pthread_mach_thread_np(pthread_self())
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(info.user_time.seconds) * 1_000_000_000 + UInt64(info.user_time.microseconds) * 1_000
        let system = UInt64(info.system_time.seconds) * 1_000_000_000 + UInt64(info.system_time.microseconds) * 1_000
        return user + system
    }

    /// The process's footprint (what Activity Monitor and jetsam count), MB.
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

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count) * p).rounded(.up)) - 1))
        return sorted[index]
    }
}

extension ListBenchRecord {
    /// Writes a frame summary's numbers into the record.
    mutating func take(_ summary: ListBenchFrames.Summary) {
        frames = summary.frames
        (p50, p95, p99, max) = (summary.p50, summary.p95, summary.p99, summary.max)
        (over8ms, over16ms, hitches, hitchRatioMsPerS) = (summary.over8ms, summary.over16ms, summary.hitches, summary.hitchRatioMsPerS)
        (mainCpuP50, mainCpuP95, mainCpuP99, mainCpuMax) = (summary.cpuP50, summary.cpuP95, summary.cpuP99, summary.cpuMax)
        blankFrames = summary.blankFrames
        counters["refreshMs"] = summary.refreshMs
        counters["mainCpuTotalMs"] = summary.cpuTotalMs
        counters["mainCpuOver16"] = Double(summary.cpuOver16)
        for (offset, ms) in summary.actionCpu.enumerated() { counters["actionCpu\(offset)"] = ms }
        if !summary.actionCpu.isEmpty { counters["actionCpuMax"] = summary.actionCpuMax }
    }
}
#endif

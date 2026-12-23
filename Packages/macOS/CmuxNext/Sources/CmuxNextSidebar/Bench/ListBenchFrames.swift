#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxMetalListCore
import CmuxNextCompat
import CmuxNextWakeups
import Darwin
import QuartzCore

/// The list bench's clock and frame meter: a client of the list window's `FrameScheduler` (the display link the
/// list's own springs and autoscroll tick on), so the driver's steps run once per display refresh of the screen the
/// list is on, and each refresh's numbers are taken where a person sees them. No stall ticks: only real refreshes.
///
/// - Interval (`p50` ... `max`, `hitches`): between the refreshes at which the screen showed the list current, on the
///   display's refresh grid (the ticks' target times). A list of views reaches the screen with the main thread's
///   commit: the refresh after the commit that followed a tick (`commits`). A Metal list reaches it with its present:
///   the refresh its frame was presented at (the drawable's `presentedTime`, or the present callback's time where the
///   display reports none), and at a commit with no frame due, the refresh its newest frame was presented at or the
///   commit's, the later. With frames drawn on a render thread, the main thread's ticks stayed on time through a fold
///   whose screen showed no new frame for 450 to 490 ms (cmux23, r19); the ticks' own intervals stay as `tick*`.
/// - Main-thread CPU: the main thread's own CPU (`thread_info` user + system) between two ticks: the frame's work. The
///   meter's own reads (the blank check) are taken out.
/// - Blank, doubled, lagging: at each tick, the visible slots the screen fills with nothing, with a row twice, or the
///   Metal frame on screen at another offset than the views (``ListBenchSubject/screenCheck()``), read after the
///   previous frame's work committed: what that frame showed.
/// - CPU besides the main thread's: every thread of the process between two ticks (`procCpu*`), the render thread's
///   per frame drawn and the GPU's per frame (`renderCpu*`, `gpu*`, a Metal list's).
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
        /// The display-link ticks' own intervals (the numbers before the screen's).
        var tick = Intervals()
        /// Where the intervals came from: 0 commits (a list of views, or a Metal list whose frames go out in the commit's
        /// transaction on a display that reports no present time), 1 the display's present times, 2 the present
        /// callbacks' times; -1 too few screen frames, so the ticks' numbers stand in.
        var screenSource = 0
        var doubledFrames = 0, lagFrames = 0, viewLagFrames = 0
        var procCpuP50 = 0.0, procCpuP95 = 0.0, procCpuMax = 0.0, procCpuTotalMs = 0.0
        var renderCpuP95 = 0.0, renderCpuTotalMs = 0.0, renderFrames = 0
        var gpuP95 = 0.0, gpuMax = 0.0, gpuTotalMs = 0.0, gpuFrames = 0
        /// The same frames through r21's meter (66c1ef3f): each frame placed at its present callback and checked
        /// against the newest frame called back (``ListBenchSubject/calledBackScreenCheck()``). Equal to the above
        /// for a list of views; for a Metal list the difference is the meter's alone.
        var v1 = Intervals(), v1Source = 0
        var v1Blank = 0, v1Doubled = 0, v1Lag = 0, v1ViewLag = 0
    }

    /// One series of frame intervals' numbers.
    struct Intervals: Equatable {
        var frames = 0
        var p50 = 0.0, p95 = 0.0, p99 = 0.0, max = 0.0
        var over8ms = 0, over16ms = 0, hitches = 0
        var hitchRatioMsPerS = 0.0

        init() {}

        init(_ intervals: [Double], refreshMs: Double) {
            var hitches = 0, hitchMs = 0.0
            for interval in intervals where interval > refreshMs * 1.5 {
                hitches += 1
                hitchMs += interval - refreshMs
            }
            let seconds = intervals.reduce(0, +) / 1000
            frames = intervals.count
            (p50, p95, p99) = (ListBenchFrames.percentile(intervals, 0.5), ListBenchFrames.percentile(intervals, 0.95),
                                ListBenchFrames.percentile(intervals, 0.99))
            max = intervals.max() ?? 0
            // The baseline thresholds (reports/metal-transcript/baseline-mac.md, FrameStats).
            over8ms = intervals.filter { $0 > 8.83 }.count
            over16ms = intervals.filter { $0 > 17.2 }.count
            self.hitches = hitches
            hitchRatioMsPerS = seconds > 0 ? hitchMs / seconds : 0
        }
    }

    /// A main-thread commit after a tick: when it ended, whether the list still owed a frame, and its newest frame.
    struct Commit: Equatable {
        var time: Double
        var due: Bool
        var serial: Int
        /// The list's frames go out in the commit's transaction (``ListBenchSubject/presentsWithCommit``).
        var withTransaction = false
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
    private var doubledFrames = 0, lagFrames = 0, viewLagFrames = 0
    private var v1Screen = (blank: 0, doubled: 0, lag: 0, viewLag: 0)
    private var lastProcCPU: UInt64 = 0
    private var procCpu: [Double] = []
    private var commits: [Commit] = []
    /// The first recorded tick's target time (a refresh of the display: the grid's origin) and the last tick's.
    private var gridStart: CFTimeInterval?
    private var gridEnd: CFTimeInterval = 0
    /// A tick ran in this turn: the commit observer notes the turn's commit.
    private var tickTurn = false
    private var commitObserver: MainRunLoopObserver?
    /// The refresh interval the link reports (`targetTimestamp - timestamp`), seconds.
    private(set) var refresh: Double = 1.0 / 120.0
    /// The list measured: read each tick while recording (`screenCheck`), at each commit (`frameDue`, `madeSerial`),
    /// and around each recording (`beginPresents`, `endPresents`).
    weak var subject: (any ListBenchSubject)?
    /// Read each tick while recording until it first holds (the meter's time, not the frame's): `open`'s rows shown.
    var readyCheck: (() -> Bool)?
    /// The target display time of the first recorded tick at which `readyCheck` held: the frame that showed it.
    private(set) var firstReady: CFTimeInterval?

    init(view: NSView) {
        self.view = view
    }

    func start() {
        client.activate()
        guard commitObserver == nil else { return }
        // After Core Animation's commit (order 2,000,000) in the turn a tick ran: when the frame's changes left.
        commitObserver = MainRunLoopObserver(activities: [.beforeWaiting, .exit], order: 2_000_001,
                                             drawsNothingAfterCommit: true) { [weak self] _ in
            self?.committed()
        }
    }

    func stop() {
        client.deactivate()
        lastTimestamp = nil
        commitObserver?.invalidate()
        commitObserver = nil
    }

    private func committed() {
        guard tickTurn else { return }
        tickTurn = false
        guard recording else { return }
        commits.append(Commit(time: CACurrentMediaTime(), due: subject?.frameDue ?? false, serial: subject?.madeSerial ?? 0,
                              withTransaction: subject?.presentsWithCommit ?? false))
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
        (doubledFrames, lagFrames, viewLagFrames) = (0, 0, 0)
        v1Screen = (0, 0, 0, 0)
        procCpu.removeAll(keepingCapacity: true)
        commits.removeAll(keepingCapacity: true)
        gridStart = nil
        firstReady = nil
        subject?.beginPresents()
        // The last tick's timestamp stays: work done before the next tick (a load, a lift) is that tick's interval.
        lastCPU = Self.mainThreadCPUNanos()
        lastProcCPU = ListPresentLog.processCPUNanos()
        recording = true
    }

    func endRecording() -> Summary {
        recording = false
        let refreshMs = refresh * 1000
        let ticks = Intervals(intervals, refreshMs: refreshMs)
        let taken = subject?.endPresents()
        let presents = taken?.presents ?? []
        let slots = Self.screenSlots(commits: commits, presents: presents, grid: gridStart ?? 0, refresh: refresh,
                                     until: gridEnd + refresh)
        let screenIntervals = zip(slots.dropFirst(), slots).map { Double($0 - $1) * refreshMs }
        let screen = screenIntervals.count >= 2 ? Intervals(screenIntervals, refreshMs: refreshMs) : ticks
        let unreported = presents.contains { !$0.reported }
        let withCommits = commits.contains { $0.withTransaction }
        let source = screenIntervals.count < 2 ? -1 : presents.isEmpty || (unreported && withCommits) ? 0 : unreported ? 2 : 1
        let v1Commits = commits.map { Commit(time: $0.time, due: $0.due, serial: $0.serial) }
        let v1Slots = Self.screenSlots(commits: v1Commits, presents: presents, grid: gridStart ?? 0, refresh: refresh,
                                       until: gridEnd + refresh)
        let v1Intervals = zip(v1Slots.dropFirst(), v1Slots).map { Double($0 - $1) * refreshMs }
        let v1Source = v1Intervals.count < 2 ? -1 : presents.isEmpty ? 0 : unreported ? 2 : 1
        let gpu = taken?.gpuMs ?? [], render = taken?.renderCpuMs ?? []
        return Summary(
            frames: screen.frames, p50: screen.p50, p95: screen.p95, p99: screen.p99, max: screen.max,
            over8ms: screen.over8ms, over16ms: screen.over16ms, hitches: screen.hitches,
            hitchRatioMsPerS: screen.hitchRatioMsPerS,
            cpuP50: Self.percentile(cpu, 0.5), cpuP95: Self.percentile(cpu, 0.95),
            cpuP99: Self.percentile(cpu, 0.99), cpuMax: cpu.max() ?? 0,
            cpuTotalMs: cpu.reduce(0, +), cpuOver16: cpu.filter { $0 > 16 }.count,
            actionCpu: Self.afterActions(cpu, actionFrames, frames: 4),
            actionCpuMax: actionFrames.compactMap { $0 < cpu.count ? cpu[$0] : nil }.max() ?? 0,
            blankFrames: blankFrames, refreshMs: refreshMs, tick: ticks, screenSource: source,
            doubledFrames: doubledFrames, lagFrames: lagFrames, viewLagFrames: viewLagFrames,
            procCpuP50: Self.percentile(procCpu, 0.5), procCpuP95: Self.percentile(procCpu, 0.95),
            procCpuMax: procCpu.max() ?? 0, procCpuTotalMs: procCpu.reduce(0, +),
            renderCpuP95: Self.percentile(render, 0.95), renderCpuTotalMs: render.reduce(0, +), renderFrames: render.count,
            gpuP95: Self.percentile(gpu, 0.95), gpuMax: gpu.max() ?? 0, gpuTotalMs: gpu.reduce(0, +), gpuFrames: gpu.count,
            v1: v1Intervals.count >= 2 ? Intervals(v1Intervals, refreshMs: refreshMs) : ticks, v1Source: v1Source,
            v1Blank: v1Screen.blank, v1Doubled: v1Screen.doubled, v1Lag: v1Screen.lag, v1ViewLag: v1Screen.viewLag)
    }

    /// The refreshes (as indices on the grid from `grid`, one each `refresh` seconds) at which the screen showed the list
    /// current, sorted and distinct, up to `until`. A commit shows at the first refresh after it; one that left a frame
    /// due shows nothing new. A present shows at its refresh: the display's own time is on the grid (rounded), the
    /// callback's comes just after it (floored). A commit with no frame due shows once its newest frame was presented
    /// (`serial` 0, a list of views, needs no present); a frame never presented never shows. A frame presented in the
    /// commit's transaction (`withTransaction`) shows with the commit, as views do, unless the display reports a later
    /// present time: a present callback's own time places nothing then, since on a display that reports none it comes
    /// a refresh or more after the screen showed the frame. (A frame the transaction lost leaves its frame due.)
    /// Regression: on r21 (66c1ef3f, cmux19) callbacks one or two refreshes late put two commits' frames on one refresh,
    /// and the n5000 over-list fling's Metal p95 read 16.7 ms against the views' 8.3.
    static func screenSlots(commits: [Commit], presents: [ListPresentLog.Present], grid: Double, refresh: Double,
                            until: Double) -> [Int] {
        guard refresh > 0 else { return [] }
        func position(_ time: Double) -> Double { (time - grid) / refresh }
        let withCommits = commits.contains { $0.withTransaction }
        var presentedAt: [Int: Int] = [:], reportedAt: [Int: Int] = [:]
        var slots = Set<Int>()
        for present in presents where present.time >= grid && present.time <= until {
            let x = position(present.time)
            let slot = Int(present.reported ? x.rounded() : (x + 1e-6).rounded(.down))
            presentedAt[present.serial] = min(presentedAt[present.serial] ?? .max, slot)
            if present.reported { reportedAt[present.serial] = min(reportedAt[present.serial] ?? .max, slot) }
            if present.reported || !withCommits { slots.insert(slot) }
        }
        for commit in commits where !commit.due && commit.time >= grid && commit.time <= until {
            let shown = Int((position(commit.time) - 1e-6).rounded(.up))
            if commit.serial == 0 {
                slots.insert(shown)
            } else if commit.withTransaction {
                slots.insert(max(shown, reportedAt[commit.serial] ?? shown))
            } else if let present = presentedAt[commit.serial] {
                slots.insert(max(shown, present))
            }
        }
        return slots.sorted()
    }

    private func tick(_ tick: FrameTick) {
        let now = tick.timestamp
        if let interval = tick.refreshInterval, interval > 0 { refresh = interval }
        if recording {
            let cpuNow = Self.mainThreadCPUNanos()
            if let lastTimestamp { intervals.append((now - lastTimestamp) * 1000) }
            if let lastCPU, let cpuNow { cpu.append(Double(cpuNow &- lastCPU) / 1_000_000) }
            if gridStart == nil { gridStart = tick.targetTimestamp }
            gridEnd = tick.targetTimestamp
            let procNow = ListPresentLog.processCPUNanos()
            procCpu.append(Double(procNow &- lastProcCPU) / 1_000_000)
            if let subject {
                let screen = subject.screenCheck()
                if screen.blank > 0 { blankFrames += 1 }
                if screen.doubled > 0 { doubledFrames += 1 }
                if screen.lagging { lagFrames += 1 }
                if screen.viewLagging { viewLagFrames += 1 }
                let v1 = subject.calledBackScreenCheck()
                if v1.blank > 0 { v1Screen.blank += 1 }
                if v1.doubled > 0 { v1Screen.doubled += 1 }
                if v1.lagging { v1Screen.lag += 1 }
                if v1.viewLagging { v1Screen.viewLag += 1 }
            }
            if firstReady == nil, let readyCheck, readyCheck() { firstReady = tick.targetTimestamp }
            // The check is the meter's work, not the frame's: the next frame's CPU starts after it.
            lastCPU = Self.mainThreadCPUNanos()
            lastProcCPU = ListPresentLog.processCPUNanos()
        }
        lastTimestamp = now
        tickTurn = true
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
        counters["screenSource"] = Double(summary.screenSource)
        let tick = summary.tick
        counters["tickP50"] = tick.p50
        counters["tickP95"] = tick.p95
        counters["tickP99"] = tick.p99
        counters["tickMax"] = tick.max
        counters["tickFrames"] = Double(tick.frames)
        counters["tickOver8ms"] = Double(tick.over8ms)
        counters["tickOver16ms"] = Double(tick.over16ms)
        counters["tickHitches"] = Double(tick.hitches)
        counters["doubledFrames"] = Double(summary.doubledFrames)
        counters["lagFrames"] = Double(summary.lagFrames)
        counters["viewLagFrames"] = Double(summary.viewLagFrames)
        counters["procCpuP50"] = summary.procCpuP50
        counters["procCpuP95"] = summary.procCpuP95
        counters["procCpuMax"] = summary.procCpuMax
        counters["procCpuTotalMs"] = summary.procCpuTotalMs
        if summary.renderFrames > 0 {
            counters["renderCpuP95"] = summary.renderCpuP95
            counters["renderCpuTotalMs"] = summary.renderCpuTotalMs
        }
        if summary.gpuFrames > 0 {
            counters["gpuP95"] = summary.gpuP95
            counters["gpuMax"] = summary.gpuMax
            counters["gpuTotalMs"] = summary.gpuTotalMs
        }
        counters["mainCpuTotalMs"] = summary.cpuTotalMs
        let v1 = summary.v1
        counters["v1P50"] = v1.p50
        counters["v1P95"] = v1.p95
        counters["v1Max"] = v1.max
        counters["v1Frames"] = Double(v1.frames)
        counters["v1Hitches"] = Double(v1.hitches)
        counters["v1Source"] = Double(summary.v1Source)
        counters["v1BlankFrames"] = Double(summary.v1Blank)
        counters["v1DoubledFrames"] = Double(summary.v1Doubled)
        counters["v1LagFrames"] = Double(summary.v1Lag)
        counters["v1ViewLagFrames"] = Double(summary.v1ViewLag)
        counters["mainCpuOver16"] = Double(summary.cpuOver16)
        for (offset, ms) in summary.actionCpu.enumerated() { counters["actionCpu\(offset)"] = ms }
        if !summary.actionCpu.isEmpty { counters["actionCpuMax"] = summary.actionCpuMax }
    }
}
#endif

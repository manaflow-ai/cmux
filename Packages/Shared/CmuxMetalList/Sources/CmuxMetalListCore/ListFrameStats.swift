// Source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/FrameStats.swift (feat-cmux-next-metal-transcript), extended
// with blank frames and row layout counters and folded into ListBenchRecord; dedupe into one shared package later.
import Foundation

/// What frames cost while the list moves: the main thread's CPU per frame, the GPU's, and the time between frames
/// as they reached the screen (`presentedTime`), which is what the person sees; plus blank frames and rows laid
/// out. Thread safe: GPU and present callbacks arrive on Metal's threads.
public final class ListFrameStats: @unchecked Sendable {
    private let lock = NSLock()
    private var cpu: [Double] = []
    private var gpu: [Double] = []
    private var presented: [Double] = []
    /// When each frame's work started (the display-link tick that drew it): the intervals when a display reports no
    /// present times (a virtual display's drawables report `presentedTime` 0).
    private var drawn: [Double] = []
    private var blankFrames = 0
    private var syncLayouts = 0
    private var visitedRows: [Int] = []
    private var quads: [Int] = []
    private var recording = false
    private var startCounters = ListEngineCounters()
    private var endCounters = ListEngineCounters()

    /// The last frame's main-thread build and encode, ms, whether or not a phase records (a host's profiler).
    public private(set) var lastCpuMs = 0.0
    /// Where the last frame's `lastCpuMs` went (a host's profiler): wall time, waits included.
    public private(set) var lastSteps = ListFrameSteps()
    /// Frames laid out but not drawn: they placed exactly what the screen showed (`ListSurface.drawsAlike`).
    public private(set) var framesSkipped = 0

    public init() {}

    public var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recording
    }

    /// Starts a phase. `counters` are the engine's at the start (the phase reports the difference).
    public func begin(counters: ListEngineCounters = ListEngineCounters()) {
        lock.lock()
        cpu.removeAll(); gpu.removeAll(); presented.removeAll(); drawn.removeAll(); visitedRows.removeAll()
        quads.removeAll()
        blankFrames = 0; syncLayouts = 0
        startCounters = counters
        endCounters = counters
        recording = true
        lock.unlock()
    }

    /// One frame built and encoded on the main thread.
    public func recordFrame(started: Double, cpuMs: Double, frame: ListFrame, quads quadCount: Int,
                            steps: ListFrameSteps = ListFrameSteps()) {
        lock.lock()
        defer { lock.unlock() }
        lastCpuMs = cpuMs
        lastSteps = steps
        guard recording else { return }
        drawn.append(started)
        cpu.append(cpuMs)
        visitedRows.append(frame.visitedRows)
        quads.append(quadCount)
        syncLayouts += frame.syncLayouts
        if frame.blankRows > 0 { blankFrames += 1 }
    }

    /// A frame laid out and not drawn: the last frame's numbers are zero.
    public func recordSkipped() {
        lock.lock()
        lastCpuMs = 0
        lastSteps = ListFrameSteps()
        framesSkipped += 1
        lock.unlock()
    }

    public func recordGPU(_ ms: Double) {
        lock.lock()
        if recording { gpu.append(ms) }
        lock.unlock()
    }

    public func recordPresented(_ time: Double) {
        guard time > 0 else { return }
        lock.lock()
        if recording { presented.append(time) }
        lock.unlock()
    }

    /// Ends the phase and writes its numbers into `record` (intervals, hitches, CPU, blank frames, counters).
    /// `refreshInterval` is the display's (1/120 on ProMotion).
    public func end(into record: inout ListBenchRecord, refreshInterval: Double, counters: ListEngineCounters) {
        lock.lock()
        recording = false
        let cpu = cpu, gpu = gpu, visited = visitedRows, quads = quads
        let usesPresented = presented.count > 1
        let times = (usesPresented ? presented : drawn).sorted()
        let blank = blankFrames, sync = syncLayouts, start = startCounters
        lock.unlock()

        var intervals: [Double] = []
        if times.count > 1 { for i in 1..<times.count { intervals.append((times[i] - times[i - 1]) * 1000) } }
        let refreshMs = refreshInterval * 1000
        var hitches = 0, hitchMs = 0.0
        for interval in intervals where interval > refreshMs * 1.5 {
            hitches += 1
            hitchMs += interval - refreshMs
        }
        let seconds = intervals.reduce(0, +) / 1000
        record.frames = cpu.count
        record.p50 = Self.percentile(intervals, 0.5)
        record.p95 = Self.percentile(intervals, 0.95)
        record.p99 = Self.percentile(intervals, 0.99)
        record.max = intervals.max() ?? 0
        record.over8ms = intervals.filter { $0 > 8.83 }.count
        record.over16ms = intervals.filter { $0 > 17.2 }.count
        record.hitches = hitches
        record.hitchRatioMsPerS = seconds > 0 ? hitchMs / seconds : 0
        record.mainCpuP50 = Self.percentile(cpu, 0.5)
        record.mainCpuP95 = Self.percentile(cpu, 0.95)
        record.mainCpuP99 = Self.percentile(cpu, 0.99)
        record.mainCpuMax = cpu.max() ?? 0
        record.blankFrames = blank
        record.counters["intervalSourcePresented"] = usesPresented ? 1 : 0
        record.counters["gpuP50"] = Self.percentile(gpu, 0.5)
        record.counters["gpuP95"] = Self.percentile(gpu, 0.95)
        record.counters["gpuMax"] = gpu.max() ?? 0
        record.counters["refreshMs"] = refreshMs
        record.counters["syncLayouts"] = Double(sync)
        record.counters["rowsLaidOut"] = Double(counters.rowsLaidOut - start.rowsLaidOut)
        record.counters["backgroundLayouts"] = Double(counters.backgroundLayouts - start.backgroundLayouts)
        record.counters["visitedRowsP95"] = Self.percentile(visited.map(Double.init), 0.95)
        record.counters["quadsP95"] = Self.percentile(quads.map(Double.init), 0.95)
        record.counters["snapshotsApplied"] = Double(counters.snapshotsApplied - start.snapshotsApplied)
    }

    public static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count) * p).rounded(.up)) - 1))
        return sorted[index]
    }
}

/// The process's memory footprint (what Activity Monitor and jetsam count), MB.
public func listFootprintMB() -> Double {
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

/// One frame's main-thread time by step, ms, wall clock: the engine's layout (`ListLayoutEngine.frame(at:)`), building
/// the quads (glyphs rasterized into the atlas included), the wait for a frame in flight on the GPU, the wait for a
/// drawable, and encoding. The waits block the thread without using its CPU.
public struct ListFrameSteps: Equatable, Sendable {
    public var layout = 0.0
    public var build = 0.0
    public var gpuWait = 0.0
    public var drawableWait = 0.0
    public var encode = 0.0

    public init(layout: Double = 0, build: Double = 0, gpuWait: Double = 0, drawableWait: Double = 0, encode: Double = 0) {
        self.layout = layout
        self.build = build
        self.gpuWait = gpuWait
        self.drawableWait = drawableWait
        self.encode = encode
    }

    /// Named as a host's profiler records them.
    public var named: [(String, Double)] {
        [("layout", layout), ("build", build), ("gpuWait", gpuWait), ("drawableWait", drawableWait), ("encode", encode)]
    }
}

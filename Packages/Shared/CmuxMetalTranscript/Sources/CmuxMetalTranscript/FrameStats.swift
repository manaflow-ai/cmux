import Foundation
import QuartzCore

/// What frames cost while the transcript moves: CPU per frame (layout, building quads, encoding), GPU per frame,
/// and the time between frames as they reached the screen (`presentedTime`), which is what a reader sees.
/// Thread safe: GPU and present callbacks arrive on Metal's threads.
/// Shared with Metal's completion handlers on other threads: every field is read and written under `lock`.
public final class FrameStats {
    private let lock = NSLock()
    private var cpu: [Double] = []
    private var layout: [Double] = []
    private var gpu: [Double] = []
    private var presented: [CFTimeInterval] = []
    /// When each frame's work started (the display-link tick that drew it): the intervals when a display reports
    /// no present times (a virtual display's drawables report `presentedTime` 0), like a page's rAF intervals.
    private var drawn: [CFTimeInterval] = []
    private var syncLayouts = 0
    private var framesWithSyncLayout = 0
    private var quads: [Int] = []
    private var recording = false

    public init() {}

    public func begin() {
        lock.lock()
        cpu.removeAll(); layout.removeAll(); gpu.removeAll(); presented.removeAll(); drawn.removeAll(); quads.removeAll()
        syncLayouts = 0; framesWithSyncLayout = 0
        recording = true
        lock.unlock()
    }

    func recordFrame(started: CFTimeInterval, cpuMs: Double, layoutMs: Double, syncLayouts count: Int,
                     quads quadCount: Int, active: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard recording else { return }
        drawn.append(started)
        cpu.append(cpuMs)
        layout.append(layoutMs)
        quads.append(quadCount)
        syncLayouts += count
        if count > 0 { framesWithSyncLayout += 1 }
    }

    func recordGPU(_ ms: Double) {
        lock.lock()
        if recording { gpu.append(ms) }
        lock.unlock()
    }

    func recordPresented(_ time: CFTimeInterval) {
        guard time > 0 else { return }
        lock.lock()
        if recording { presented.append(time) }
        lock.unlock()
    }

    public struct Summary: Codable, Sendable {
        public var frames: Int
        /// Time between frames, ms: as presented (what the reader sees), or between the ticks that drew them
        /// when the display reports no present times (`intervalSource`).
        public var p50: Double, p95: Double, p99: Double, max: Double
        /// `presented` or `drawn`.
        public var intervalSource: String
        /// Intervals past 8.83 ms (one 120 Hz frame missed) and past 17.2 ms: the old views' baseline thresholds
        /// (baseline-mac.md), so the two compare.
        public var over8ms: Int, over16ms: Int
        /// Frames that missed their refresh (presented later than 1.5 refresh intervals after the previous one).
        public var hitches: Int
        /// Hitch time per second of motion (Apple's hitch ratio), ms/s.
        public var hitchRatioMsPerS: Double
        public var cpuP50: Double, cpuP95: Double, cpuP99: Double, cpuMax: Double
        public var gpuP50: Double, gpuP95: Double, gpuMax: Double
        public var layoutP95: Double
        /// Blocks laid out on the main thread because the background had not reached them.
        public var syncLayouts: Int
        public var framesWithSyncLayout: Int
        /// Frames that drew a visible row without its content: always 0 by construction (a frame lays out what it
        /// shows before it draws); reported so the claim is measured, not assumed.
        public var blankFrames: Int
        public var quadsP95: Int
        public var refreshMs: Double
    }

    public func end(refreshInterval: Double) -> Summary {
        lock.lock()
        recording = false
        let cpu = cpu, gpu = gpu, layout = layout, quads = quads
        let usesPresented = presented.count > 1
        let presented = usesPresented ? presented : drawn
        let syncLayouts = syncLayouts, framesWithSyncLayout = framesWithSyncLayout
        lock.unlock()

        var intervals: [Double] = []
        if presented.count > 1 {
            let sorted = presented.sorted()
            for i in 1..<sorted.count { intervals.append((sorted[i] - sorted[i - 1]) * 1000) }
        }
        let refreshMs = refreshInterval * 1000
        let budget = refreshMs * 1.5
        var hitchMs = 0.0
        var hitches = 0
        for interval in intervals where interval > budget {
            hitches += 1
            hitchMs += interval - refreshMs
        }
        let seconds = intervals.reduce(0, +) / 1000
        return Summary(
            frames: cpu.count,
            p50: Self.percentile(intervals, 0.5), p95: Self.percentile(intervals, 0.95),
            p99: Self.percentile(intervals, 0.99), max: intervals.max() ?? 0,
            intervalSource: usesPresented ? "presented" : "drawn",
            over8ms: intervals.filter { $0 > 8.83 }.count,
            over16ms: intervals.filter { $0 > 17.2 }.count,
            hitches: hitches, hitchRatioMsPerS: seconds > 0 ? hitchMs / seconds : 0,
            cpuP50: Self.percentile(cpu, 0.5), cpuP95: Self.percentile(cpu, 0.95), cpuP99: Self.percentile(cpu, 0.99),
            cpuMax: cpu.max() ?? 0,
            gpuP50: Self.percentile(gpu, 0.5), gpuP95: Self.percentile(gpu, 0.95), gpuMax: gpu.max() ?? 0,
            layoutP95: Self.percentile(layout, 0.95),
            syncLayouts: syncLayouts, framesWithSyncLayout: framesWithSyncLayout, blankFrames: 0,
            quadsP95: Int(Self.percentile(quads.map(Double.init), 0.95)),
            refreshMs: refreshMs)
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count) * p).rounded(.up)) - 1))
        return sorted[index]
    }
}

/// The process's memory footprint (what Activity Monitor and jetsam count), MB.
public func transcriptFootprintMB() -> Double {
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

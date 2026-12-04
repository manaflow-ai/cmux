import Foundation
#if DEBUG && os(iOS)
import QuartzCore
import UIKit
#endif

/// The paged strip's benchmark probe (DEBUG, `CMUX_STRIP_PERF=1`; `StripScrollPerfUITests`).
/// Code on the page-change path counts its work here (a body run, a card prepared, a terminal
/// attached) and times the calls suspected of holding the main thread. Outside a DEBUG build
/// with the probe on, both are no-ops.
@MainActor
public enum StripPerf {
    /// One unit of work named `key` (`n` of them) in the open window.
    public static func count(_ key: String, _ n: Int = 1) {
        #if DEBUG && os(iOS)
        StripPerfProbe.shared?.add(key, n)
        #endif
    }

    /// Runs `body`, adding its main-thread time to `key` in the open window.
    public static func measure<T>(_ key: String, _ body: () throws -> T) rethrows -> T {
        #if DEBUG && os(iOS)
        if let probe = StripPerfProbe.shared {
            let start = CACurrentMediaTime()
            let result = try body()
            probe.time(key, CACurrentMediaTime() - start)
            return result
        }
        #endif
        return try body()
    }

    /// Starts the probe at launch (it listens for the test's windows from then on).
    public static func start() {
        #if DEBUG && os(iOS)
        _ = StripPerfProbe.shared
        #endif
    }
}

#if DEBUG && os(iOS)
/// Measures one gesture at a time. The UI test opens a window with a Darwin notification
/// `dev.cmux.mobile.stripperf.begin.<gesture>` and closes it with `dev.cmux.mobile.stripperf.end`;
/// the window's summary is one line of `Documents/strip-perf.jsonl` (and `STRIPPERF` on stdout):
/// - every display frame's interval (CADisplayLink): frame time p50/p95/p99, hitches (a frame
///   later than 1.5 frame durations) with their time over a frame, and the hitch time ratio (ms
///   of hitch per second);
/// - every main run loop wake's busy time (a CFRunLoopObserver from after waiting to before
///   waiting): p95/p99 and the longest;
/// - the app's CPU (getrusage, every thread) over the window's wall time;
/// - memory (phys_footprint) at the start, its peak and at the end;
/// - the work counted and timed through `StripPerf`, per key.
@MainActor
final class StripPerfProbe {
    static let shared: StripPerfProbe? = ProcessInfo.processInfo.environment["CMUX_STRIP_PERF"] == "1" ? StripPerfProbe() : nil
    nonisolated static let prefix = "dev.cmux.mobile.stripperf."
    nonisolated static let gestures = ["idle", "slow-drag", "normal-drag", "fast-flick", "rapid-flicks", "quick-scrub",
                                       "new-tab-end", "close-mid", "live-update"]

    struct Timing: Codable {
        var n = 0
        var ms = 0.0
        var maxMs = 0.0
    }

    struct Summary: Codable {
        var gesture: String
        var label: String
        var durationMs: Double
        var frames: Int
        var maxFPS: Int
        var frameP50Ms: Double
        var frameP95Ms: Double
        var frameP99Ms: Double
        var frameMaxMs: Double
        var hitches: Int
        var hitchMs: Double
        /// Hitch time per second of the window (Apple's hitch time ratio, ms/s).
        var hitchRatio: Double
        var mainBusyP95Ms: Double
        var mainBusyP99Ms: Double
        var mainBusyMaxMs: Double
        var cpuPct: Double
        var memStartMB: Double
        var memPeakMB: Double
        var memEndMB: Double
        var counts: [String: Int]
        var times: [String: Timing]
    }

    private struct Window {
        var gesture: String
        var start: CFTimeInterval
        var cpu: Double
        var mem: UInt64
        var memPeak: UInt64
        var frames: [Double] = []
        var busy: [Double] = []
        var counts: [String: Int] = [:]
        var times: [String: Timing] = [:]
    }

    private var window: Window?
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval?
    private var frameDuration = 1.0 / 60
    private var awakeSince: CFTimeInterval?
    private var observer: CFRunLoopObserver?
    private var tick = 0
    private let label = ProcessInfo.processInfo.environment["CMUX_STRIP_PERF_CASE"] ?? "-"

    private init() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for name in Self.gestures.map({ "begin." + $0 }) + ["end"] {
            CFNotificationCenterAddObserver(center, nil, { _, _, name, _, _ in
                guard let raw = name?.rawValue as String? else { return }
                let action = String(raw.dropFirst(StripPerfProbe.prefix.count))
                Task { @MainActor in StripPerfProbe.shared?.received(action) }
            }, (Self.prefix + name) as CFString, nil, .deliverImmediately)
        }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue,
                                                          true, Int.max) { _, activity in
            MainActor.assumeIsolated { StripPerfProbe.shared?.runLoop(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func add(_ key: String, _ n: Int) {
        guard window != nil else { return }
        window?.counts[key, default: 0] += n
    }

    func time(_ key: String, _ seconds: Double) {
        guard window != nil else { return }
        let ms = seconds * 1000
        var t = window?.times[key] ?? Timing()
        t.n += 1
        t.ms += ms
        t.maxMs = max(t.maxMs, ms)
        window?.times[key] = t
    }

    private func received(_ action: String) {
        if action == "end" { return end() }
        guard action.hasPrefix("begin.") else { return }
        end()
        let now = CACurrentMediaTime()
        let mem = Self.footprint()
        window = Window(gesture: String(action.dropFirst("begin.".count)), start: now, cpu: Self.cpuSeconds(), mem: mem, memPeak: mem)
        lastFrame = nil
        awakeSince = nil
        if link == nil {
            let l = CADisplayLink(target: StripPerfLinkProxy.shared, selector: #selector(StripPerfLinkProxy.fire(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            l.add(to: .main, forMode: .common)
            link = l
        }
    }

    fileprivate func frame(_ link: CADisplayLink) {
        frameDuration = max(0.001, link.targetTimestamp - link.timestamp)
        guard window != nil else { return }
        if let lastFrame { window?.frames.append(link.timestamp - lastFrame) }
        lastFrame = link.timestamp
        tick += 1
        if tick % 6 == 0, let w = window { window?.memPeak = max(w.memPeak, Self.footprint()) }
    }

    private func runLoop(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .afterWaiting {
            awakeSince = now
        } else if let since = awakeSince {
            awakeSince = nil
            if window != nil { window?.busy.append(now - since) }
        }
    }

    private func end() {
        guard let w = window else { return }
        window = nil
        link?.invalidate()
        link = nil
        let now = CACurrentMediaTime()
        let wall = max(0.001, now - w.start)
        let memEnd = Self.footprint()
        let frames = w.frames.map { $0 * 1000 }
        let budget = frameDuration * 1000
        let late = frames.filter { $0 > budget * 1.5 }
        let hitchMs = late.reduce(0) { $0 + ($1 - budget) }
        let busy = w.busy.map { $0 * 1000 }
        let mb = { (b: UInt64) in (Double(b) / 1_048_576 * 10).rounded() / 10 }
        let summary = Summary(
            gesture: w.gesture, label: label, durationMs: Self.round(wall * 1000), frames: frames.count,
            maxFPS: Int((1 / frameDuration).rounded()),
            frameP50Ms: Self.percentile(frames, 0.5), frameP95Ms: Self.percentile(frames, 0.95),
            frameP99Ms: Self.percentile(frames, 0.99), frameMaxMs: Self.round(frames.max() ?? 0),
            hitches: late.count, hitchMs: Self.round(hitchMs), hitchRatio: Self.round(hitchMs / wall),
            mainBusyP95Ms: Self.percentile(busy, 0.95), mainBusyP99Ms: Self.percentile(busy, 0.99),
            mainBusyMaxMs: Self.round(busy.max() ?? 0),
            cpuPct: Self.round((Self.cpuSeconds() - w.cpu) / wall * 100),
            memStartMB: mb(w.mem), memPeakMB: mb(max(w.memPeak, memEnd)), memEndMB: mb(memEnd),
            counts: w.counts, times: w.times.mapValues { Timing(n: $0.n, ms: Self.round($0.ms), maxMs: Self.round($0.maxMs)) })
        Self.write(summary)
    }

    private static func write(_ summary: Summary) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(summary), let line = String(data: data, encoding: .utf8) else { return }
        print("STRIPPERF \(line)")
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("strip-perf.jsonl")
        let row = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: row)
            try? handle.close()
        } else {
            try? row.write(to: url)
        }
    }

    private static func round(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return round(sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))])
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

}

/// CADisplayLink retains its target.
@MainActor
private final class StripPerfLinkProxy: NSObject {
    static let shared = StripPerfLinkProxy()
    @objc func fire(_ link: CADisplayLink) { StripPerfProbe.shared?.frame(link) }
}
#endif

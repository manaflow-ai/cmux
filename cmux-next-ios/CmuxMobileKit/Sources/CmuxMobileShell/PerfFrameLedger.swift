// DEBUG and Demo builds only: what the main thread did between each pair of frames, for the live
// performance dashboard (`perf.dashboard`; `PerfDashboardSampler` owns it and sends its sums).
#if os(iOS) && DEBUG
import Darwin
import Foundation
import UIKit

/// The sums of one sample's frames, by what the main thread did in each: its own CPU time, and how
/// long its run loop was awake.
///
/// The display link's gaps alone cannot say whose a long gap was. On a screen where nothing moves
/// iOS calls the link at 30 Hz while it names a 60 Hz target; five days of an iPhone 16 Plus's
/// samples (2026-12-06 to 12-11) had 2,095 seconds that read "300 to 500 ms late a second" with a
/// longest frame of 33 ms and the main thread at 1 percent, in every build, the ones after the
/// steady-cadence rule too (`PerfDashboardCore.cadence`): a second that is part moving and part
/// still is not a steady cadence. A gap is the main thread's only when the main thread was awake
/// across it: to miss a frame it has to be busy from before one refresh until after the next. So
/// a gap of 1.5 frames or more counts as late only when the run loop was awake for most of a
/// frame in it (`lateBusy`); the others are counted apart (`slow`), and are not hitches.
///
/// CPU time is the measure a loaded host does not move: a simulator's frame times swing with its
/// Mac's load, the main thread's own running time between two frames does much less.
enum PerfFrameLedger {
    /// One frame: the gap since the frame before and the link's nominal gap (seconds), the main
    /// thread's CPU time in it and the time its run loop was awake in it (ms), and whether the
    /// run loop was tracking a touch or a scroll's coast when the frame came.
    struct Frame: Sendable, Equatable {
        var interval: Double
        var nominal: Double
        var cpuMs: Double
        var busyMs: Double
        var tracking: Bool
    }

    /// A gap this many nominal frames long skipped at least one frame.
    static let lateGap = 1.5
    /// The run loop awake this much of a nominal frame, in a long gap: the gap was the main thread's.
    static let lateBusy = 0.75

    /// Whether `frame` was late by the main thread's doing.
    static func isLate(_ frame: Frame) -> Bool {
        frame.nominal > 0.001 && frame.interval > frame.nominal * lateGap && frame.busyMs >= frame.nominal * 1000 * lateBusy
    }

    /// The sums the dashboard's sample carries under `ledger`. Milliseconds, and counts of frames.
    ///
    /// - `frames`, `moving`: frames in the sample, and those with the run loop tracking.
    /// - `cpuP50`, `cpuP99`, `cpuMax`, `cpuSum`: the main thread's CPU time in one frame.
    /// - `over8`, `over12`, `over16`: frames whose main-thread CPU time was over 8, 12 and 16.7 ms.
    /// - `busyMax`: the longest the run loop was awake in one frame.
    /// - `late`, `lateMs`, `lateMax`: frames late by the main thread's doing, the time they were
    ///   late by (the gap less one nominal frame), and the longest such gap.
    /// - `blocked`, `blockedMs`: the late frames in which the thread ran for under half the time
    ///   its run loop was awake (it waited: a lock, another process, the disk, or no core), and
    ///   their late time.
    /// - `slow`, `slowMs`: long gaps with the main thread idle (the link called less often). Not hitches.
    /// - `mCpuP50`, `mCpuP99`, `mCpuMax`, `mOver8`, `mOver12`, `mOver16`, `mLate`, `mLateMs`: the
    ///   same over the moving frames only.
    static func summary(_ frames: [Frame]) -> [String: Double] {
        guard !frames.isEmpty else { return [:] }
        var out: [String: Double] = [:]
        func add(_ frames: [Frame], _ lead: String) {
            let cpu = frames.map(\.cpuMs).sorted()
            func percentile(_ p: Double) -> Double {
                guard !cpu.isEmpty else { return 0 }
                return cpu[min(cpu.count - 1, max(0, Int((p * Double(cpu.count)).rounded(.up)) - 1))]
            }
            func key(_ name: String) -> String {
                guard !lead.isEmpty else { return name }
                return lead + name.prefix(1).uppercased() + String(name.dropFirst())
            }
            out[key("cpuP50")] = percentile(0.50)
            out[key("cpuP99")] = percentile(0.99)
            out[key("cpuMax")] = cpu.last ?? 0
            out[key("over8")] = Double(cpu.filter { $0 > 8 }.count)
            out[key("over12")] = Double(cpu.filter { $0 > 12 }.count)
            out[key("over16")] = Double(cpu.filter { $0 > 16.7 }.count)
            var late = 0
            var lateMs = 0.0
            for frame in frames where isLate(frame) {
                late += 1
                lateMs += (frame.interval - frame.nominal) * 1000
            }
            out[key("late")] = Double(late)
            out[key("lateMs")] = lateMs
        }
        add(frames, "")
        let moving = frames.filter(\.tracking)
        out["frames"] = Double(frames.count)
        out["moving"] = Double(moving.count)
        if !moving.isEmpty { add(moving, "m") }
        out["cpuSum"] = frames.reduce(0) { $0 + $1.cpuMs }
        out["busyMax"] = frames.map(\.busyMs).max() ?? 0
        var lateMax = 0.0
        var blocked = 0
        var blockedMs = 0.0
        var slow = 0
        var slowMs = 0.0
        for frame in frames where frame.nominal > 0.001 && frame.interval > frame.nominal * lateGap {
            let over = (frame.interval - frame.nominal) * 1000
            if isLate(frame) {
                lateMax = max(lateMax, frame.interval * 1000)
                if frame.cpuMs < frame.busyMs * 0.5 {
                    blocked += 1
                    blockedMs += over
                }
            } else {
                slow += 1
                slowMs += over
            }
        }
        out["lateMax"] = lateMax
        out["blocked"] = Double(blocked)
        out["blockedMs"] = blockedMs
        out["slow"] = Double(slow)
        out["slowMs"] = slowMs
        return out
    }
}

/// Reads, at each display-link tick, what the main thread did since the tick before: its CPU time
/// (the thread's own clock, read on the thread) and how long its run loop was awake (an observer
/// on the loop's sleep and wake). Main thread only; one clock read a tick and two a loop turn.
@MainActor
final class PerfFrameMeter {
    struct Reading: Sendable, Equatable {
        var cpuMs: Double
        var busyMs: Double
        var tracking: Bool
    }

    private var observer: CFRunLoopObserver?
    private var lastCPU: UInt64 = 0
    /// When the run loop last woke (uptime, ns); nil while it waits.
    private var awakeSince: UInt64?
    /// Awake time of the loop turns that ended since the last tick (ns).
    private var busy: UInt64 = 0
    /// What this meter itself cost the main thread since `takeSelfMs()` (its ticks, and the screen probe's reads).
    private var selfNs: UInt64 = 0

    private static func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    private static func threadCPU() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    func start() {
        guard observer == nil else { return }
        lastCPU = Self.threadCPU()
        // Started from the main thread at work: the loop is awake.
        awakeSince = Self.uptime()
        busy = 0
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue
        // Last among the loop's observers: the turn's own work (Core Animation's commit too) is before the sleep.
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities, true, CFIndex.max) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.turn(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func stop() {
        guard let observer else { return }
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = nil
    }

    private func turn(_ activity: CFRunLoopActivity) {
        let now = Self.uptime()
        if activity == .beforeWaiting {
            if let since = awakeSince, now > since { busy += now - since }
            awakeSince = nil
        } else {
            awakeSince = now
        }
    }

    /// The reading since the last call. From the display link's callback.
    func tick() -> Reading {
        let now = Self.uptime()
        let cpu = Self.threadCPU()
        var awake = busy
        if let since = awakeSince, now > since {
            awake += now - since
            awakeSince = now
        }
        busy = 0
        let reading = Reading(cpuMs: Double(cpu &- lastCPU) / 1_000_000, busyMs: Double(awake) / 1_000_000,
                              tracking: RunLoop.current.currentMode == .tracking)
        lastCPU = cpu
        selfNs += Self.threadCPU() &- cpu
        return reading
    }

    /// Times `work` as this meter's own cost (the screen probe's read).
    func counted<T>(_ work: () -> T) -> T {
        let before = Self.threadCPU()
        defer { selfNs += Self.threadCPU() &- before }
        return work()
    }

    /// The main-thread CPU time the meter's own reads took since the last call (ms).
    func takeSelfMs() -> Double {
        defer { selfNs = 0 }
        return Double(selfNs) / 1_000_000
    }
}

/// Which of the app's lists is on screen, as one of a few fixed words: a stall's place. It names
/// no workspace, chat or title.
///
/// The lists are found by their classes' names, so nothing in them knows of the probe: `chat`
/// (an agent chat's transcript), `workspaces` (the Workspaces list), `chief` (a Chief
/// conversation), else `other`. A page mounted beside the one on screen (the tabs keep their
/// neighbours) is not on screen. The list found is kept while it stays on screen; the windows are
/// walked again when it leaves, and at most every `walkEvery` while none is found.
@MainActor
struct PerfScreenProbe {
    nonisolated static let other = "other"
    nonisolated static let walkEvery: CFTimeInterval = 3
    /// The most views one walk reads.
    nonisolated static let walkLimit = 6000
    /// A list's class name ends in one of these (after its module's name).
    private static let lists: [(suffix: String, label: String)] = [
        (".ChatTranscriptCollectionView", "chat"),
        (".WorkspacesCollectionView", "workspaces"),
        (".TranscriptCollectionView", "chief"),
    ]

    private weak var found: UIView?
    private var label = PerfScreenProbe.other
    private var walkedAt: CFTimeInterval = -.infinity

    /// The word for the list on screen now. `now` is the display link's clock.
    mutating func read(now: CFTimeInterval) -> String {
        if let found, Self.shown(found) > 0 { return label }
        if found != nil {
            // The list that was on screen left it: look again now.
            found = nil
            label = Self.other
        } else if now - walkedAt < Self.walkEvery {
            return label
        }
        walkedAt = now
        var best: (view: UIView, label: String, area: CGFloat)?
        var left = Self.walkLimit
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene, scene.activationState == .foregroundActive else { continue }
            for window in scene.windows where !window.isHidden {
                var stack: [UIView] = [window]
                while let view = stack.popLast(), left > 0 {
                    left -= 1
                    if view is UIScrollView {
                        let name = NSStringFromClass(type(of: view))
                        if let list = Self.lists.first(where: { name.hasSuffix($0.suffix) }) {
                            let area = Self.shown(view)
                            if area > (best?.area ?? 0) { best = (view, list.label, area) }
                            // A list's own rows hold no other list.
                            continue
                        }
                    }
                    for child in view.subviews where !child.isHidden { stack.append(child) }
                }
            }
        }
        found = best?.view
        label = best?.label ?? Self.other
        return label
    }

    /// The area of `view` inside its window (0: off screen, hidden, or in no window).
    private static func shown(_ view: UIView) -> CGFloat {
        guard let window = view.window, !view.isHidden, view.alpha > 0.01 else { return 0 }
        let visible = view.convert(view.bounds, to: nil).intersection(window.bounds)
        guard !visible.isNull, visible.width > 1, visible.height > 1 else { return 0 }
        // A page beside the one on screen during a swipe shows a strip: under a quarter is not the screen.
        let area = visible.width * visible.height
        return area * 4 >= window.bounds.width * window.bounds.height ? area : 0
    }
}

/// A hold of the main thread made on request, to prove the recorder end to end (a bench's launch
/// environment only): `CMUX_MOBILE_PERF_INDUCE=wait:120,busy:120` holds the main thread for 120 ms
/// waiting (it runs nothing) and then for 120 ms running, a few seconds after the dashboard's
/// sampler starts. Each must arrive at the collector as one stall whose stack names the function
/// below that made it, the first with almost no CPU time and the second with about as much as
/// its length.
enum PerfInduce {
    static let variable = "CMUX_MOBILE_PERF_INDUCE"
    static let firstAfter: TimeInterval = 6
    static let apart: TimeInterval = 3

    @MainActor
    static func scheduleIfRequested(note: @escaping @Sendable (String) -> Void) {
        guard let plan = ProcessInfo.processInfo.environment[variable], !plan.isEmpty else { return }
        var delay = firstAfter
        for item in plan.split(separator: ",") {
            let fields = item.split(separator: ":")
            guard fields.count == 2, let ms = Double(fields[1]), (1...2000).contains(ms) else { continue }
            let kind = String(fields[0])
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                switch kind {
                case "wait":
                    note("wait \(Int(ms))")
                    inducedWaitOnMainThread(ms: ms)
                case "busy":
                    note("busy \(Int(ms))")
                    inducedBusyLoopOnMainThread(ms: ms)
                default: break
                }
            }
            delay += apart
        }
    }

    /// Waits `ms` without running: a sleep taken up again each time a signal ends it early (the
    /// stall sampler's own signal does, every few milliseconds).
    @inline(never)
    static func inducedWaitOnMainThread(ms: Double) {
        let end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(ms * 1_000_000)
        while true {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard now < end else { return }
            let left = end - now
            var wait = timespec(tv_sec: Int(left / 1_000_000_000), tv_nsec: Int(left % 1_000_000_000))
            nanosleep(&wait, nil)
        }
    }

    /// Runs for `ms` of wall time without a break.
    @inline(never)
    static func inducedBusyLoopOnMainThread(ms: Double) {
        let end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(ms * 1_000_000)
        var turns: UInt64 = 0
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < end { turns &+= 1 }
        _ = turns
    }
}
#endif

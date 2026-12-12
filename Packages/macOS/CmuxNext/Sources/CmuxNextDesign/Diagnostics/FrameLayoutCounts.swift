public import AppKit

/// `debug.frames`' layout counts per display frame, from ``LayoutPassGuard``'s counters: the `NSView.layout()` calls and
/// window layout passes in each frame, and in DEV and bench builds which window each pass laid out, by its role
/// (``WindowPassTally``: FRAME OWNER S1B finding 4, an extra pass in a borderless window's `NSNextStepFrame`). In those
/// builds also the window display passes in each frame, and the late ones: a window's second or later display pass in
/// one transaction, and a layout pass after its display pass (``WindowDisplayPasses``).
@MainActor
public struct FrameLayoutCounts {
    public private(set) var viewLayouts: [Int] = []
    public private(set) var windowLayouts: [Int] = []
    private var mark = (view: 0, window: 0)
    #if DEBUG || CMUX_BENCH_HOOKS
    private var windows = WindowPassTally()
    public private(set) var windowDisplays: [Int] = []
    public private(set) var lateDisplays: [Int] = []
    public private(set) var lateLayouts: [Int] = []
    private var displayMark = (passes: 0, late: 0, lateLayouts: 0)
    #endif

    public init() {}

    /// Counts from now.
    public mutating func reset() {
        viewLayouts.removeAll(keepingCapacity: true)
        windowLayouts.removeAll(keepingCapacity: true)
        mark = (LayoutPassGuard.shared.viewLayoutCalls, LayoutPassGuard.shared.windowLayoutPasses)
        #if DEBUG || CMUX_BENCH_HOOKS
        windows.reset()
        windowDisplays.removeAll(keepingCapacity: true)
        lateDisplays.removeAll(keepingCapacity: true)
        lateLayouts.removeAll(keepingCapacity: true)
        let displays = LayoutPassGuard.shared.displayPasses
        displayMark = (displays.passes, displays.late, displays.lateLayouts)
        #endif
    }

    /// `debug.frames` started: whether a late display pass names the view that asked for it (`late_views`).
    public func start(namesLateViews: Bool) {
        #if DEBUG || CMUX_BENCH_HOOKS
        LayoutPassGuard.shared.displayPasses.namesLateViews = namesLateViews
        #endif
    }

    /// `debug.frames` stopped: no more counting per window.
    public mutating func stop() {
        #if DEBUG || CMUX_BENCH_HOOKS
        windows.stop()
        LayoutPassGuard.shared.displayPasses.namesLateViews = false
        #endif
    }

    /// One display frame: its counts since the last frame (kept when `records`; the marks always move).
    public mutating func frame(records: Bool) {
        let guardian = LayoutPassGuard.shared
        let passes = guardian.windowLayoutPasses &- mark.window
        if records {
            viewLayouts.append(guardian.viewLayoutCalls &- mark.view)
            windowLayouts.append(passes)
        }
        #if DEBUG || CMUX_BENCH_HOOKS
        windows.frame(windowPasses: passes, records: records)
        let displays = LayoutPassGuard.shared.displayPasses
        if records {
            windowDisplays.append(displays.passes &- displayMark.passes)
            lateDisplays.append(displays.late &- displayMark.late)
            lateLayouts.append(displays.lateLayouts &- displayMark.lateLayouts)
        }
        displayMark = (displays.passes, displays.late, displays.lateLayouts)
        #endif
        mark = (guardian.viewLayoutCalls, guardian.windowLayoutPasses)
    }

    /// The `debug.frames` fields, as Foundation values: totals, and with `raw` the per-frame arrays.
    public func report(raw: Bool) -> [String: Any] {
        var report: [String: Any] = ["view_layouts": viewLayouts.reduce(0, +), "view_layouts_max": viewLayouts.max() ?? 0,
                                     "window_layouts": windowLayouts.reduce(0, +)]
        #if DEBUG || CMUX_BENCH_HOOKS
        // Window layout passes by window role: passes, frames with one or more, frames with two or more, the most in a frame.
        report["window_passes"] = windows.roles.mapValues { ["passes": $0.passes, "frames": $0.frames, "frames_2_plus": $0.framesTwoOrMore, "max": $0.max] }
        report["window_passes_no_slot"] = LayoutPassGuard.shared.passesInNoSlot
        if raw { report["window_passes_per_frame"] = windows.perFrame }
        // Window display passes, every window; those beyond a window's first in one transaction (a view invalidated while
        // Core Animation displayed the layers: AppKit then walks every layer of the app) and the frames with one; the layout
        // passes after a window's display pass in one transaction (a view asked for layout there); the frames with either.
        report["window_displays"] = windowDisplays.reduce(0, +)
        report["window_displays_late"] = lateDisplays.reduce(0, +)
        report["window_displays_frames_2_plus"] = lateDisplays.filter { $0 > 0 }.count
        report["window_layouts_late"] = lateLayouts.reduce(0, +)
        report["window_late_frames"] = zip(lateDisplays, lateLayouts).filter { $0 + $1 > 0 }.count
        let displays = LayoutPassGuard.shared.displayPasses
        if displays.namesLateViews { report["window_displays_late_views"] = displays.lateViews }
        if raw {
            report["window_displays_per_frame"] = windowDisplays
            report["window_displays_late_per_frame"] = lateDisplays
            report["window_layouts_late_per_frame"] = lateLayouts
        }
        #endif
        if raw { (report["view_layouts_per_frame"], report["window_layouts_per_frame"]) = (viewLayouts, windowLayouts) }
        return report
    }
}

extension Array where Element == Double {
    /// The value at `p` (0...1) of an ascending array, nearest rank; 0 when empty (`debug.frames`' percentiles).
    public nonisolated func sortedPercentile(_ p: Double) -> Double {
        guard !isEmpty else { return 0 }
        return self[Swift.min(count - 1, Int((Double(count - 1) * p).rounded()))]
    }
}

#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextDesign
import CmuxNextTerminalGeometry
import GhosttyNextKit
import IOSurface
import QuartzCore

/// `debug.motion`'s count of what no wait covers any more: a terminal's frame of a new size that shows while that
/// size's own grid still waits in the grid coalescer's window (one grid per display refresh), so the size shows before
/// its PTY has the grid. Until the grid goes the program cannot draw at it, and the frame is the program's last
/// picture clipped or padded (a full-screen program) or Ghostty's own reflow (the primary screen). It counts those
/// presents and times the longest such span, from the present to the next grid that goes: at most the coalescer's
/// window. It only counts; nothing reads it but the trace.
struct TerminalGridAheadTrace {
    /// The grid of each size last asked of Ghostty, newest last, at most 8.
    private var sizes: [(size: CGSize, grid: TerminalGridSize)] = []
    /// Since when this view shows a size whose grid its PTY has not been sent.
    private var showsSince: CFTimeInterval?
    private var longest: CFTimeInterval = 0
    /// Presents of a size whose own grid still waited, cumulative.
    private(set) var presents = 0

    /// `size` was asked of Ghostty and fits `grid`.
    mutating func asked(_ size: CGSize, grid: TerminalGridSize?) {
        guard let grid else { return }
        sizes.removeAll { $0.size == size }
        sizes.append((size, grid))
        if sizes.count > 8 { sizes.removeFirst() }
    }

    /// A frame of `size` showed while `waiting` waited in the coalescer's window.
    mutating func showed(_ size: CGSize?, waiting: TerminalGridSize?) {
        guard let size, let waiting, sizes.last(where: { $0.size == size })?.grid == waiting else { return }
        presents += 1
        if showsSince == nil { showsSince = CACurrentMediaTime() }
    }

    /// A grid went to the PTY owner.
    mutating func sent() {
        guard let since = showsSince else { return }
        longest = max(longest, CACurrentMediaTime() - since)
        showsSince = nil
    }

    /// The grid that waited was dropped (its view is hidden, closed or detached): nothing shows ahead of it.
    mutating func dropped() {
        showsSince = nil
    }

    /// The longest span in ms, the one that runs now included.
    var longestMs: Double {
        max(longest, showsSince.map { CACurrentMediaTime() - $0 } ?? 0) * 1000
    }
}

extension TerminalSurfaceView {
    /// Adds `motionSample` to `debug.motion`'s trace samplers, once: a static `let` runs its initializer one time (the
    /// first surface view reads it).
    static let motionSamplerRegistration: Void = MotionDebug.registeredSamplers.append(motionSample)

    /// `debug.motion` `trace_*` sampler (FRAME OWNER S4 defect (a): which present path drew each terminal frame in a
    /// drag): per display frame, each shown terminal surface as `terminal`:
    /// `[x, y, width, height, shown width px, shown height px, frames, off-main presents, fresh presents,
    /// display passes, main draws, late presents, owned, presenter, host frame, covered, commit waits,
    /// ahead of grid presents, ahead of grid longest ms]`.
    /// The rect is the surface layer in window points with a top-left origin (the committed model); `shown` is the
    /// IOSurface the layer shows (0 before the first frame); the counters are Ghostty's render counters, cumulative
    /// (a frame that went through main is one of `frames` that is neither an off-main nor a fresh present);
    /// `owned` is 1 once its window's commit owns its frame (every made surface, cmux-ad m19); `presenter` is
    /// ``TerminalFramePresenter/debugState(of:)`` (request, watch, commit or -); `host frame` is what
    /// `ghostty_surface_host_frame` answers now without presenting (owned only, else "-"); `covered` is 1 while the
    /// surface's layer, or a layer over it in its window, has no opacity: an unzoom shows the pane's last picture in
    /// its place then (`PaneCommitMotion.closeOver`), so the size in this row is not what the screen shows; `commit
    /// waits` is the frame ticks at which a split, a close, a zoom or an unzoom waited on for this terminal's frame of
    /// its new size, cumulative (``TerminalCommitWait/waits``); `ahead of grid presents` and `ahead of grid longest ms`
    /// are ``TerminalGridAheadTrace``'s count and longest span, cumulative: frames of a new size that showed before
    /// their PTY had the grid. It reads only while the trace records; nothing runs when it does not.
    static func motionSample(_ view: NSView) -> [String: [Any]]? {
        guard let surfaceView = view as? TerminalSurfaceView else { return nil }
        guard let window = surfaceView.window, let surface = surfaceView.surface, !surfaceView.isHiddenOrHasHiddenAncestor,
              let layer = surfaceView.layer, let root = window.contentView?.layer else { return [:] }
        let rect = layer.convert(layer.bounds, to: root)
        let height = root.bounds.height
        let top = root.isGeometryFlipped ? rect.minY : height - rect.maxY
        func rounded(_ value: CGFloat) -> Double { (Double(value) * 100).rounded() / 100 }
        let shown = surfaceView.presentedFrame
        let counters = ghostty_surface_render_counters(surface)
        let owned = surfaceView.frameOwnership.embedderPresents
        let presenter = TerminalFramePresenter.forWindow(window).debugState(of: surfaceView)
        var covered = false
        var above: CALayer? = layer
        while let next = above, !covered {
            covered = next.opacity == 0
            above = next === root ? nil : next.superlayer
        }
        let row: [Any] = [rounded(rect.minX), rounded(top), rounded(rect.width), rounded(rect.height),
                          shown?.width ?? 0, shown?.height ?? 0,
                          counters.frames, counters.host_off_main_presents, counters.host_fresh_presents,
                          counters.host_display_passes, counters.host_main_draws, counters.host_late_presents,
                          owned ? 1 : 0, presenter, owned ? Self.name(surfaceView.hostFrame(present: false)) : "-",
                          covered ? 1 : 0, (surfaceView.superview as? TerminalHostView)?.commitWait.waits ?? 0,
                          surfaceView.frameOwnership.gridTrace.presents, rounded(surfaceView.frameOwnership.gridTrace.longestMs)]
        return ["terminal": [row]]
    }

    private static func name(_ state: ghostty_host_frame_e) -> String {
        switch state {
        case GHOSTTY_HOST_FRAME_NONE: "none"
        case GHOSTTY_HOST_FRAME_HIDDEN: "hidden"
        case GHOSTTY_HOST_FRAME_SHOWN: "shown"
        case GHOSTTY_HOST_FRAME_READY: "ready"
        case GHOSTTY_HOST_FRAME_READY_PROGRAM: "ready_program"
        case GHOSTTY_HOST_FRAME_PRESENTED: "presented"
        case GHOSTTY_HOST_FRAME_PENDING: "pending"
        case GHOSTTY_HOST_FRAME_HELD: "held"
        default: "other"
        }
    }
}
#endif

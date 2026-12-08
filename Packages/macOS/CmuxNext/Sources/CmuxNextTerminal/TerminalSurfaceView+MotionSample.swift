#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextDesign
import GhosttyNextKit
import IOSurface

extension TerminalSurfaceView {
    /// Adds `motionSample` to `debug.motion`'s trace samplers, once: a static `let` runs its initializer one time (the
    /// first surface view reads it).
    static let motionSamplerRegistration: Void = MotionDebug.registeredSamplers.append(motionSample)

    /// `debug.motion` `trace_*` sampler (FRAME OWNER S4 defect (a): which present path drew each terminal frame in a
    /// drag): per display frame, each shown terminal surface as `terminal`:
    /// `[x, y, width, height, shown width px, shown height px, frames, off-main presents, fresh presents,
    /// display passes, main draws, late presents, owned, presenter, host frame, covered, commit waits]`.
    /// The rect is the surface layer in window points with a top-left origin (the committed model); `shown` is the
    /// IOSurface the layer shows (0 before the first frame); the counters are Ghostty's render counters, cumulative
    /// (a frame that went through main is one of `frames` that is neither an off-main nor a fresh present);
    /// `owned` is 1 once its window's commit owns its frame (every made surface, cmux-ad m19); `presenter` is
    /// ``TerminalFramePresenter/debugState(of:)`` (request, watch, commit or -); `host frame` is what
    /// `ghostty_surface_host_frame` answers now without presenting (owned only, else "-"); `covered` is 1 while the
    /// surface's layer, or a layer over it in its window, has no opacity: an unzoom shows the pane's last picture in
    /// its place then (`PaneCommitMotion.closeOver`), so the size in this row is not what the screen shows; `commit
    /// waits` is the frame ticks at which a split, a close, a zoom or an unzoom waited on for this terminal's frame of
    /// its new size, cumulative (``TerminalCommitWait/waits``). It reads only while the trace records; nothing runs
    /// when it does not.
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
                          covered ? 1 : 0, (surfaceView.superview as? TerminalHostView)?.commitWait.waits ?? 0]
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

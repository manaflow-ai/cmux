public import AppKit
import GhosttyNextKit

extension TerminalSurfaceView {
    /// Hidden in a workspace its window laid out at a new size while it is away (``HiddenWorkspacePresettle``):
    /// Ghostty takes the size the view has now and the PTY its grid, once, so the program redraws while it is away and
    /// the terminal shows at the new size, drawn, when it is shown again (Leo 2026-11-29: "i go back and then it
    /// re-renders instead of simply already being at hte new position"). Every other hidden terminal still only records
    /// its size (PL-script A3). True when it sized the surface; nothing for a shown view, one with no surface, or one
    /// in a pane's motion or a drag.
    @discardableResult
    public func settleHiddenSize() -> Bool {
        guard !isShown, window != nil, let surface, !isInPaneMotion, !isFollowingResizeGesture else { return false }
        let pixels = toBacking(bounds.size)
        guard pixels.width >= 1, pixels.height >= 1 else { return false }
        setSurfacePixels(pixels, on: surface)
        let size = ghostty_surface_size(surface)
        guard let grid = Self.grid(fitting: size) else { return true }
        publish(size: size, grid: grid)
        if let report = geometry.viewSized(grid, force: pendingForcedReport, holding: false) {
            pendingForcedReport = false
            gridReports.now(report)
        }
        return true
    }

    /// Settles every terminal under `root` (``settleHiddenSize()``); a terminal's own subviews are not searched.
    /// The number it sized.
    @discardableResult
    public static func settleHidden(in root: NSView) -> Int {
        root.subviews.reduce(0) { settled, child in
            if let terminal = child as? TerminalSurfaceView { return settled + (terminal.settleHiddenSize() ? 1 : 0) }
            return settled + settleHidden(in: child)
        }
    }
}

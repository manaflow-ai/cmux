import AppKit
import GhosttyNextKit

/// What a layout change asks of a terminal before it shows (``TerminalHostView/commitWillResize(by:ready:)``).
extension TerminalSurfaceView {
    /// Whether a layout change may wait for this terminal's frame at its new size: its window's commit owns its frame
    /// and it shows.
    var drawsForCommit: Bool { frameOwnership.embedderPresents && isShown && surface != nil }

    /// Whether the size drawn ahead for the next commit has its frame: Ghostty has the size and is past drawing it. A
    /// size that has not gone to Ghostty yet (it goes after its turn's pass) is not drawn; none at all is nothing to
    /// wait for.
    var aheadIsDrawn: Bool {
        #if DEBUG || CMUX_BENCH_HOOKS
        if let drawn = frameOwnership.aheadDrawnForTests { return drawn }
        #endif
        if frameOwnership.pendingAhead != nil { return false }
        guard frameOwnership.ahead != nil else { return true }
        return hostFrame(present: false) != GHOSTTY_HOST_FRAME_PENDING
    }
}

import AppKit
import CmuxNextAgentPane
import CmuxNextDesign

/// The window keeps the outgoing workspace (`WindowRootView.show`, `PanePaintHold`) until this one's first frame is its content (`WorkspaceFirstFrame`):
/// its shown pages that never painted (a cold or new workspace's chat or New Tab page), and any child surface whose committed size/scale mismatches
/// the target reveal rect or whose volatile frame was purged (including views deferred via `WindowEntryHandoff`). Else it shows at once, and Cmd-N's reserved
/// view (parked, not hidden: drawn off screen before the key) does at any size: its pages catch up in place (the user, 2026-11-28: resizing never waits).
extension WorkspaceContentView: PaneFirstPaintGated {
    var awaitsFirstPaint: Bool {
        guard isHidden || !isParkedOffScreen else { return false }
        let targetSize = pendingRevealTarget?.size ?? (autoresizingMask.isEmpty && !isHidden ? frame.size : superview?.bounds.size) // shown arranged beside a dock: its own frame
        let sizeChanged = targetSize.map { $0.width >= 1 && $0.height >= 1 && (abs(frame.width - $0.width) > 0.5 || abs(frame.height - $0.height) > 0.5) } ?? false
        let scaleChanged = pendingRevealTarget.flatMap { target in explicitBackingScale.map { abs($0 - target.scale) > 0.01 } } ?? false
        let firstFrame = WorkspaceFirstFrame(of: self)
        return firstFrame.awaits(resized: sizeChanged || scaleChanged || firstFrame.hasChildMismatchOrPendingReveal(targetSize: targetSize))
    }

    func whenFirstPainted(_ body: @escaping () -> Void) {
        WorkspaceFirstFrame(of: self).whenReady { [weak self] in
            if let window = self?.window as? ShellWindow { window.afterLayoutPass(body) } else { body() }
        }
    }
}

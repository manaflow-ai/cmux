import AppKit
import CmuxNextAgentPane
import CmuxNextDesign

/// The window keeps the outgoing workspace (`WindowRootView.show`, `PanePaintHold`) until this one's first frame is its
/// content (`WorkspaceFirstFrame`): its shown pages that never painted (a cold or new workspace's chat or New Tab page),
/// and any child surface whose committed size/scale mismatches the target reveal rect or whose volatile frame was purged
/// (including views deferred via `WindowEntryHandoff`). Shown again at its committed size/scale with live frames, it shows at once.
extension WorkspaceContentView: PaneFirstPaintGated {
    var awaitsFirstPaint: Bool {
        let targetSize = pendingRevealTarget?.size ?? (autoresizingMask.isEmpty && !isHidden ? frame.size : superview?.bounds.size) // shown arranged beside a dock: its own frame
        let sizeChanged = targetSize.map { $0.width >= 1 && $0.height >= 1 && (abs(frame.width - $0.width) > 0.5 || abs(frame.height - $0.height) > 0.5) } ?? false
        let scaleChanged = pendingRevealTarget.flatMap { target in explicitBackingScale.map { abs($0 - target.scale) > 0.01 } } ?? false
        let firstFrame = WorkspaceFirstFrame(of: self)
        let childNeedsRedraw = firstFrame.hasChildMismatchOrPendingReveal(targetSize: targetSize)
        // Not while a person drags the window's edge: the size moves on with every step, so no page draws at it in time and
        // the wait only ended at its limit, over half a second with the workspace before still on screen.
        let resizing = window?.inLiveResize == true
        return firstFrame.awaits(resized: !resizing && (sizeChanged || scaleChanged || childNeedsRedraw), prerendered: !isHidden && isParkedOffScreen && !sizeChanged && !scaleChanged && !childNeedsRedraw)
    }

    func whenFirstPainted(_ body: @escaping () -> Void) {
        WorkspaceFirstFrame(of: self).whenReady { [weak self] in
            if let window = self?.window as? ShellWindow { window.afterLayoutPass(body) } else { body() }
        }
    }
}

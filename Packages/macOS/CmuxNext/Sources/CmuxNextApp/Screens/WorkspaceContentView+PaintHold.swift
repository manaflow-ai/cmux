import AppKit
import CmuxNextAgentPane
import CmuxNextDesign

/// The window keeps the outgoing workspace (`WindowRootView.show`, `PanePaintHold`) until this one's first frame is its
/// content (`WorkspaceFirstFrame`): its shown pages that never painted (a cold or new workspace's chat or New Tab page),
/// and any child surface whose committed size/scale mismatches the target reveal rect or whose volatile frame was purged
/// (including views deferred via `WindowEntryHandoff`). Shown again at its committed size/scale with live frames, it shows at once.
extension WorkspaceContentView: PaneFirstPaintGated {
    var awaitsFirstPaint: Bool {
        let targetSize = pendingRevealTarget?.size ?? superview?.bounds.size
        let scaleChanged = pendingRevealTarget.flatMap { target in explicitBackingScale.map { abs($0 - target.scale) > 0.01 } } ?? false
        return WorkspaceFirstFrame(of: self).awaitsReveal(targetSize: targetSize, scaleChanged: scaleChanged, prerendered: !isHidden && isParkedOffScreen)
    }

    func whenFirstPainted(_ body: @escaping () -> Void) {
        WorkspaceFirstFrame(of: self).whenReady { [weak self] in
            if let window = self?.window as? ShellWindow { window.afterLayoutPass(body) } else { body() }
        }
    }
}

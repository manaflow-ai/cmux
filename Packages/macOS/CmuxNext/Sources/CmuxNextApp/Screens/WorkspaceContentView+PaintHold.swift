import AppKit
import CmuxNextAgentPane

/// The window keeps the outgoing workspace (`WindowRootView.show`, `PanePaintHold`) until this one's first frame is its
/// content (`WorkspaceFirstFrame`): its shown pages that never painted (a cold or new workspace's chat or New Tab page),
/// and, shown at another size than it was parked or held at (`LiveResizeHoldingView`), its chats at the new size (Leo
/// 2026-10-20: "we shouldn't be having these wild-ass layout shifts"). Else, every page painted, it shows at once.
extension WorkspaceContentView: PaneFirstPaintGated {
    var awaitsFirstPaint: Bool {
        let stale = superview.map { frame.size != $0.bounds.size } == true, ahead = !isHidden && isParkedOffScreen
        return WorkspaceFirstFrame(of: self).awaits(resized: stale && (isHidden || ahead), prerendered: ahead && !stale)
    }

    func whenFirstPainted(_ body: @escaping () -> Void) {
        WorkspaceFirstFrame(of: self).whenReady { [weak self] in // lays out, now or in the window's pass
            if let window = self?.window as? ShellWindow { window.afterLayoutPass(body) } else { body() }
        }
    }
}

import AppKit
import CmuxNextTerminal

// A workspace hides in place and is sized only when shown again (`WindowRootView.withdraw`): a window resized while it
// was away showed it at the old size first, its terminals resized their PTYs on the switch back and their programs
// redrew a few frames later (Leo 2026-11-29: "i leave a tab then resize another tab and then i go back and then it
// re-renders instead of simply already being at hte new position ... having layouts change across tabs in pane all at
// once would be astronomically expensive potentially, but i feel like we can do better than what we have").
//
// One workspace, not every hidden one: once a resize ends, the one parked most recently (the one a switch back shows,
// Cmd-Shift-[ or the sidebar's last) takes the window's new size in a background task of the app's scheduler, and each
// of its terminals sends its grid once (`TerminalSurfaceView.settleHiddenSize()`), so the program redraws while it is
// away. Its chats still draw at the new size when it shows: hidden, Chromium draws nothing, and the window's paint
// hold keeps the outgoing workspace until they did (`WorkspaceContentView.hiddenAtSize`). A drag's steps settle
// nothing: only its end does, once. The other parked workspaces stay as they were and settle when shown, as before.
extension WindowController {
    /// A live resize ended, or a resize with no live resize (Zoom, tiling) happened: the likely next workspace settles at
    /// the new size in the next background frame task, once however many resizes come before it runs.
    func presettleAfterResize() {
        guard !presettleQueued else { return }
        presettleQueued = true
        presettleQueue.enqueue { [weak self] in
            guard let self else { return }
            presettleQueued = false
            presettleLikelyNext()
        }
    }

    /// The parked workspace shown most recently before this one, when it hides in this window at another size than the
    /// window's content area. Not one on screen beside the shown one: it is laid out with the window.
    var likelyNextParked: WorkspaceContentController? {
        let bounds = root.contentHost.bounds
        return parked.values
            .filter { !isOnScreenBeside($0.workspace.id) && $0.workspace.id != content?.workspace.id }
            .max { $0.parkedSerial < $1.parkedSerial }
            .flatMap { next in
                let view = next.contentView
                return view.isHidden && view.superview === root.contentHost && view.frame.size != bounds.size ? next : nil
            }
    }

    /// Lays the likely next workspace out at the window's size while it stays hidden; its terminals send their grids.
    /// True when it settled one.
    @discardableResult
    func presettleLikelyNext() -> Bool {
        guard window?.inLiveResize != true, let next = likelyNextParked else { return false }
        let view = next.contentView
        view.frame = root.contentHost.bounds
        view.layoutSubtreeIfNeeded()
        var settled = 0
        func visit(_ parent: NSView) {
            for child in parent.subviews {
                if let terminal = child as? TerminalSurfaceView {
                    if terminal.settleHiddenSize() { settled += 1 }
                } else {
                    visit(child)
                }
            }
        }
        visit(view)
        Self.presettledTerminals &+= UInt64(settled)
        Self.presettles &+= 1
        return true
    }
}

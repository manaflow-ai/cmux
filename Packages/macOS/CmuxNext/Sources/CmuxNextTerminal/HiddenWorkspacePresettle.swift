public import AppKit
public import CmuxNextWakeups

/// A workspace hides in place and was sized only when shown again: a window resized while it was away showed it at the
/// old size first, its terminals resized their PTYs on the switch back and their programs redrew a few frames later
/// (Leo 2026-11-29: "i leave a tab then resize another tab and then i go back and then it re-renders instead of simply
/// already being at hte new position ... having layouts change across tabs in pane all at once would be astronomically
/// expensive potentially, but i feel like we can do better than what we have").
///
/// One workspace, not every hidden one: once a resize ends, the one hidden last (the one a switch back shows) takes
/// its host's new size in one background task of the app's scheduler, and its terminals send their grids once
/// (``TerminalSurfaceView/settleHiddenSize()``), so their programs redraw while it is away. Its chats still draw at the
/// new size when it shows (hidden, Chromium draws nothing): ``hiddenSize(of:)`` keeps the size it hid at for the
/// window's paint hold. Every other hidden workspace stays as it was and settles when shown, so a resize costs the same
/// with 1 or 12 of them. A drag's steps settle nothing; only its end does, once.
@MainActor public final class HiddenWorkspacePresettle {
    private var queue: FrameBatchQueue?
    private weak var next: NSView?
    private var hiddenAt: NSSize?
    private var queued = false
    /// Workspaces and terminals settled hidden (tests, `debug.layout_counters`).
    public private(set) var settles: UInt64 = 0
    public private(set) var settledTerminals: UInt64 = 0

    public init() {}

    /// `view` is hiding (still at its shown size): the workspace a switch back shows next.
    public func withdrew(_ view: NSView) {
        next = view
        hiddenAt = view.frame.size
    }

    /// A resize of `host` ended, or one with no live resize (Zoom, tiling) happened: the workspace hidden last settles
    /// at its new size in the next background frame task of `work`, once however many resizes come before it runs.
    public func resized(_ host: NSView, on work: MainWorkScheduler) {
        guard !queued else { return }
        queued = true
        let queue = queue ?? FrameBatchQueue(owner: "HiddenWorkspacePresettle", budgeted: .background, on: work)
        self.queue = queue
        queue.enqueue { [weak self, weak host] in
            guard let self else { return }
            queued = false
            if let host { settle(in: host) }
        }
    }

    /// Lays the workspace hidden last out at `host`'s size while it stays hidden; its terminals send their grids. True
    /// when it settled one: nothing during a live resize, for one shown again or gone, or one at that size already.
    @discardableResult
    public func settle(in host: NSView) -> Bool {
        guard host.window?.inLiveResize != true, let view = next, view.isHidden, view.superview === host,
              view.frame.size != host.bounds.size else { return false }
        view.frame = host.bounds
        view.layoutSubtreeIfNeeded()
        settledTerminals &+= UInt64(TerminalSurfaceView.settleHidden(in: view))
        settles &+= 1
        return true
    }

    /// The size `view` hid at, while it is the hidden workspace this settles: its chats drew at that size last.
    public func hiddenSize(of view: NSView) -> NSSize? {
        view === next && view.isHidden ? hiddenAt : nil
    }
}

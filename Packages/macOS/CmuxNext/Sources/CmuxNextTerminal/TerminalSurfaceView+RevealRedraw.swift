import AppKit

/// Leo 2026-11-29 (ask-c98cbfb7bb): "i leave a tab then resize another tab and then i go back and then it re-renders
/// instead of simply already being at hte new position". A hidden workspace's terminal records its size only (PL-script
/// A3); shown again at another size, Ghostty gets that size on the unhide, and until its frame at that size presents,
/// the layer showed its last frame at the old size inside the new bounds: the first frames back were the old layout,
/// then it re-rendered. The window keeps the outgoing workspace until each terminal it shows drew at its new size
/// (`WorkspaceFirstFrame`), the same hold a chat gets: no live layout of hidden workspaces, one deferred size apply on
/// reveal, before the first frame that shows it.
extension TerminalSurfaceView {
    /// It drew a frame of its own at a size it was shown at: shown again at another size, it draws again.
    public var hasShownFrame: Bool { surface != nil && wasSizedWhileShown }

    /// Runs `body` once the frame of the size the reveal's layout gives it shows (``revealLayoutDone()`` answers
    /// at once when no new size waits). Ask before that layout.
    public func whenRedrawnAfterReveal(_ body: @escaping () -> Void) {
        revealRedrawWaiters.append(body)
    }

    /// The reveal's layout is done: a size that went to Ghostty waits for its frame (``frameDidLand()``); with none,
    /// the frame it shows is already at its size.
    public func revealLayoutDone() {
        resolveRevealRedraws()
    }

    func resolveRevealRedraws() {
        guard !revealRedrawWaiters.isEmpty, !awaitsSizedFrame else { return }
        flushRevealRedraws()
    }

    /// Hidden again or out of its window: what waited for it goes on (the hold it ends is bounded anyway).
    func flushRevealRedraws() {
        guard !revealRedrawWaiters.isEmpty else { return }
        let waiters = revealRedrawWaiters
        revealRedrawWaiters = []
        waiters.forEach { $0() }
    }
}

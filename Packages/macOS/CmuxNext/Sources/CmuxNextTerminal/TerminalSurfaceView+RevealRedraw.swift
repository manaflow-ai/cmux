import AppKit
public import CmuxNextDesign

/// Leo 2026-11-29 (ask-c98cbfb7bb): "i leave a tab then resize another tab and then i go back and then it re-renders
/// instead of simply already being at hte new position". A hidden workspace's terminal records its size only (PL-script
/// A3); shown again at another size, Ghostty gets that size on the unhide, and until its frame at that size presents,
/// the layer showed its last frame at the old size inside the new bounds: the first frames back were the old layout,
/// then it re-rendered. The window keeps the outgoing workspace until each terminal it shows drew at its new size
/// (`WorkspaceFirstFrame`), the same hold a chat gets: no live layout of hidden workspaces, one deferred size apply on
/// reveal, before the first frame that shows it.
extension TerminalSurfaceView: WorkspacePageRedrawing {
    /// It was sized while shown (its grid fits a size it was shown at), so it drew a frame of its own: shown again at
    /// another size, it draws again.
    public var hasDrawnFrame: Bool { surface != nil && fittedGrid != nil }
    public var needsRevealRedraw: Bool {
        awaitsSizedFrame || awaitsPurgedRefresh
            || presentation.needsRevealRedraw(for: bounds.size, scale: resolvedBackingScale, volatilePurged: isVolatileFramePurged)
    }

    var awaitsPurgedRefresh: Bool {
        isShown && presentation.awaitsPurgedRefresh(currentPresentCount: bridge.takeUnretainedValue().presents.count)
    }

    func purgedRefreshFramePresented() {
        guard presentation.purgedWaitPresentCount != nil, !awaitsPurgedRefresh else { return }
        bridge.takeUnretainedValue().presents.setOnPresent(nil)
        presentation.didCommitFrame(size: bounds.size, scale: resolvedBackingScale, generation: frameOwnership.resizeGeneration)
        resolveRevealRedraws()
    }

    /// Runs `body` once the frame of the size the reveal's layout gives it shows (``revealLayoutDone()`` answers
    /// at once when no new size waits). Ask before that layout.
    public func whenRedrawn(_ body: @escaping () -> Void) {
        frameOwnership.revealWaiters.append(body)
    }

    /// The reveal's layout is done: a size that went to Ghostty waits for its frame (``frameDidLand()``); with none,
    /// the frame it shows is already at its size.
    public func revealLayoutDone() {
        resolveRevealRedraws()
    }

    func resolveRevealRedraws() {
        guard !frameOwnership.revealWaiters.isEmpty, !awaitsSizedFrame, !awaitsPurgedRefresh, !TerminalFirstFrame.holds(self) else { return }
        flushRevealRedraws()
    }

    /// What waits for it goes on now (a hold it ends is bounded anyway, and keyed to its own swap).
    func flushRevealRedraws() {
        presentation.clearPurgedRefreshWait(); frameOwnership.firstFrameWaits = false
        bridge.takeUnretainedValue().presents.setOnPresent(nil)
        guard !frameOwnership.revealWaiters.isEmpty else { return }
        let waiters = frameOwnership.revealWaiters
        frameOwnership.revealWaiters = []
        waiters.forEach { $0() }
    }
}

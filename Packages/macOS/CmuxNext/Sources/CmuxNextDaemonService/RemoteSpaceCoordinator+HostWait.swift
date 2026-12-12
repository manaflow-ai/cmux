public import CmuxNextDaemon

/// Remote Spaces rule D3 for windows (plans/cmux-next/remote-spaces-DESIGN.md): a window in a Space on an SSH host
/// waits in that Space for the host's workspaces and never shows another Space's workspace meanwhile. The window code
/// asks these and never reads ``SpaceComputerResolution/isHost`` itself.
extension RemoteSpaceCoordinator {
    /// Whether a window in `space` keeps to it: `space` is on an SSH host, live or connecting (not This Mac, not a cmux
    /// Cloud Space, whose new workspace shows its own creation view). Such a window draws no workspace its Space does
    /// not show: entering the Space clears the previous selection, the drawn workspace of another Space is parked, and
    /// a launch never lands This Mac's Home, its first workspace, a revealed workspace or a saved selection the Space
    /// does not show there. It shows the waiting view until the Space's own workspace comes. A host the person forgot
    /// (``hostForgotten(_:)``) keeps no window: its Space falls back as any other, or the window would wait with no end.
    public func keepsWindows(in space: ProfileID) -> Bool {
        isHostSpace(space) && !hostForgotten(space)
    }

    /// Whether `space` is bound to an SSH host, live, connecting or forgotten: no window ever draws, lands or reveals a
    /// workspace of another Space or of This Mac there (D3). A launch leaves such a window as restored, and the window
    /// repair decides (``keepsWindows(in:)``, ``RemoteSpaceCoordinator/spaceAway(from:instance:)``): one rule at launch and later.
    public func isHostSpace(_ space: ProfileID) -> Bool {
        resolution(for: space).isHost
    }

    /// Whether a window in `space`, which shows no workspace there, stays in it instead of falling back to another
    /// Space (``keepsWindows(in:)`` until the host listed): the SSH host connects, is offline, or is live but has not
    /// listed its workspaces yet. Once it listed them, a Space left empty (its last workspace closed) falls back as any other.
    public func waitsForHost(in space: ProfileID) -> Bool {
        guard keepsWindows(in: space) else { return false }
        if case .remote(let daemon) = resolution(for: space) { return !daemon.store.isLoaded }
        return true
    }
}

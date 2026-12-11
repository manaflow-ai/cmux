public import CmuxNextDaemon

/// Remote Spaces rule D3 for windows (plans/cmux-next/remote-spaces-DESIGN.md): a window in a Space on an SSH host
/// waits in that Space for the host's workspaces and never shows another Space's workspace meanwhile. The window code
/// asks this and never reads ``SpaceComputerResolution/isHost`` itself.
extension RemoteSpaceCoordinator {
    /// Whether a window in `space` keeps to it: `space` is on an SSH host, live or connecting (not This Mac, not a cmux
    /// Cloud Space, whose new workspace shows its own creation view). Such a window draws no workspace its Space does
    /// not show: entering the Space clears the previous selection, the drawn workspace of another Space is parked, and
    /// a launch never lands This Mac's Home, its first workspace, a revealed workspace or a saved selection the Space
    /// does not show there. It shows the waiting view until the Space's own workspace comes.
    public func keepsWindows(in space: ProfileID) -> Bool {
        resolution(for: space).isHost
    }

}

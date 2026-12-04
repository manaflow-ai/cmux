public import CmuxNextDaemon

/// Whether the launch window keeps what it drew from a launch snapshot the live daemon read as stale
/// (``WindowRules/launchSnapshotIsStale(_:)``). Leo, ask-a615758f19: "first frame is good, second frame ruins it, then
/// the settled frame is the same as the first frame so you shouldnt have torn down dfuring second frame". The restore
/// adopts the saved front window into the launch window right after the saved windows load (`adoptLaunchWindow`).
/// When that window shows the same live workspace and the same top page as the launch window drew, the adopt lands on
/// exactly the first frame, so emptying the window first only drew a blank frame between two equal ones. Any other
/// case (no saved front window, another workspace or page, a workspace the daemon lacks) drops it as before, so a
/// workspace the daemon does not have never stays on screen.
extension WindowRules {
    /// `shown`, `page`: the launch window's workspace and top page (`TopPageRoute.rawValue`) now. `front`: the saved
    /// front window the restore adopts (nil: none). `isLive`: the live tree has the workspace.
    public func launchKeepsDrawn(shown: String?, page: String?, front: WindowRecord?, isLive: (String) -> Bool) -> Bool {
        guard let shown, let front, isLive(shown) else { return false }
        return front.workspaceKey?.rawValue == shown && front.page == page
    }
}

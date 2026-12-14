import CmuxNextRemoteView

extension RemoteViewPageSession {
    /// How `record`'s picture maps onto the pane. A Cloud machine's desktop is fitted (aspect kept,
    /// centered, following the pane's size): its `cmux-rd` host streams the VM's fixed virtual display
    /// (Xvfb `:99`, 1920x1080) and never resizes it to the pane, so `.native` (one stream pixel per
    /// device pixel, waiting for a resize that never comes) showed it as a small box in the middle
    /// of the tab, half size on Retina (https://github.com/manaflow-ai/cmux/issues/66865).
    static func scaling(_ record: RemoteViewTabRecord) -> RemoteViewGeometry.Scaling {
        if record.cloudDesktop { return .fit }
        // A captured window keeps its own pixel size. Fit the entire window, including
        // its edges, until the owner explicitly resizes the real child window.
        if case .window = record.target { return .fit }
        return .native
    }
}

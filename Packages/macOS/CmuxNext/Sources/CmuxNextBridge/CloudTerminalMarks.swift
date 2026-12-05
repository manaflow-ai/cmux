public import CmuxNextDaemon
public import Observation

/// The terminals of this Mac that are a Cloud v2 machine's shell: the chat's Terminal opens one beside it
/// (`tab.open {kind: "terminal", machine}`, ``AgentPaneOpenTab/cloudTerminal``), a tab of this Mac's daemon whose
/// command reaches the machine. Its strip tab wears the cloud, as a Cloud machine's own terminal does
/// (`TabItem.setMachineBadge`), which a tab of this Mac never drew. Kept by the terminal's surface, in memory: a
/// terminal restarted after a relaunch is a plain shell of this Mac again.
@MainActor
@Observable
public final class CloudTerminalMarks {
    private var surfaces: Set<SurfaceID> = []

    public init() {}

    /// The terminal on `surface` is a Cloud machine's shell.
    public func mark(_ surface: SurfaceID) { surfaces.insert(surface) }

    /// Whether the terminal on `surface` wears the cloud.
    public func isMarked(_ surface: SurfaceID) -> Bool { surfaces.contains(surface) }

    /// `then`, after marking the new terminal when `cloud` (the request names a machine,
    /// `AgentPaneOpenTab.cloudTerminal`); `then` itself otherwise.
    public func marking(_ cloud: Bool, then: @escaping @MainActor (SurfaceID) -> Void) -> @MainActor (SurfaceID) -> Void {
        guard cloud else { return then }
        return { [weak self] surface in
            self?.mark(surface)
            then(surface)
        }
    }
}

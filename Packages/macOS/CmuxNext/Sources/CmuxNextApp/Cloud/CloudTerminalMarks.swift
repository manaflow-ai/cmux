import CmuxNextDaemon
import Observation

/// The terminals of this Mac that are a Cloud v2 machine's shell: the chat's Terminal opens one beside it
/// (`tab.open {kind: "terminal", machine}`, ``AgentPaneOpenTab/cloudTerminal``), a tab of this Mac's daemon whose
/// command reaches the machine. Its strip tab wears the cloud, as a Cloud machine's own terminal does
/// (`TabItem.setMachineBadge`), which a tab of this Mac never drew. Kept by the terminal's surface, in memory: a
/// terminal restarted after a relaunch is a plain shell of this Mac again.
@MainActor
@Observable
final class CloudTerminalMarks {
    private var surfaces: Set<SurfaceID> = []

    /// The terminal on `surface` is a Cloud machine's shell.
    func mark(_ surface: SurfaceID) { surfaces.insert(surface) }

    /// Whether the terminal on `surface` wears the cloud.
    func isMarked(_ surface: SurfaceID) -> Bool { surfaces.contains(surface) }
}

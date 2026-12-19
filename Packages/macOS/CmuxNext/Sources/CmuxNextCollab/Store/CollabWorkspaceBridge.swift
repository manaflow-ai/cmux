public import Foundation

/// App-supplied seam connecting `CmuxNextCollab` to real cmux services (`CloudAuth`, `MachineRegistry`, `WindowManager`).
///
/// Keeps `CmuxNextCollab` strictly decoupled from `CmuxNextApp`, `CmuxNextCloud`, and `CmuxNextDaemon`
/// so the feature stays cleanly isolated, unit-testable, and removable as one module.
@MainActor
public protocol CollabAppBridge: AnyObject {
    /// Current signed-in user identity (`id`, `displayName`), or nil when signed out.
    func currentUser() -> (id: String, displayName: String)?
    /// Teams currently available on the signed-in account.
    func availableTeams() -> [CollabTeam]
    /// Currently selected active team identifier on the signed-in account.
    func activeTeamID() -> String?
    /// Switches the app's active team via `CloudAuth.activeTeam.select(_:)`.
    func selectTeam(id: String) async throws
    /// Returns the local private workspaces and remote workspaces currently known to `MachineRegistry`.
    func workspaceCandidates() -> [CollabWorkspaceCandidate]
    /// Leaves the collaboration top page to focus the user's personal local/remote workspaces in cmux.
    func showPersonalWorkspace(id: String?)
    /// Reveals an already-connected remote workspace in cmux (never grants implicit terminal/input access).
    func revealRemoteWorkspace(remoteWorkspaceID: String) -> Bool
}

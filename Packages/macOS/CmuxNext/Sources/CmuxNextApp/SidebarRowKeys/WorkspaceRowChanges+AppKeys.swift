import CmuxNextCompat
import CmuxNextDaemon

/// The keys the app's writers know, as ``WorkspaceRowChanges`` reports.
extension WorkspaceRowChanges {
    /// The rows of the workspaces that hold `surface` may show something else now.
    func changed(surface: SurfaceID) { changed(surface: surface.rawValue) }

    /// A plain per-workspace map's write (`WorkspaceClaims.pending`): the workspaces whose value changed, came or went.
    func changed<Value: Equatable>(entriesOf now: [String: Value], from old: [String: Value]) {
        guard now != old else { return }
        changed(now.filter { old[$0.key] != $0.value }.map(\.key) + old.keys.filter { now[$0] == nil }) // one report
    }
}

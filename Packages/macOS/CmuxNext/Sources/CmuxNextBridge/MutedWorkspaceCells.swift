import CmuxNextCompat
import Foundation

/// The muted workspaces (`notifications.mutedWorkspaces`), one observed cell per settings key.
///
/// A sidebar row reads whether its own workspace is muted (``mutes(machine:workspace:localMachine:localHolds:)``), so a
/// mute or an unmute maps that workspace's row and no other. The rows read the whole set before: it was an input of
/// the sidebar's structural pass, handed to every row by value, and one mute mapped every row of the window again
/// (32 row maps and 2 rebuilds for one muted workspace among 30; the cost grew with the session).
///
/// The app's notification service writes the set here whenever its preferences change; a key whose muting did not
/// change is not written, so a preference that is not a mute wakes no row.
@MainActor public final class MutedWorkspaceCells {
    public init() {}
    private let cells = ObservedMap<String, Bool>()
    private var keys: Set<String> = []

    /// Takes the muted settings keys: writes the cells of the keys that joined or left, and no other.
    public func set(_ muted: Set<String>) {
        guard muted != keys else { return }
        for key in keys.subtracting(muted) { cells[key] = nil }
        for key in muted.subtracting(keys) { cells[key] = true }
        keys = muted
    }

    /// Whether settings key `key` is muted; observes that key only.
    public func contains(_ key: String) -> Bool { cells[key] == true }

    /// Whether `workspace` on `machine` is muted, as `NotificationWorkspaceKey.mutes` says of the whole set: its own
    /// key, or for a remote workspace the bare id a build before qualified keys saved, while no workspace on this
    /// Mac has that id. Observes the one or two keys it reads.
    public func mutes(machine: String, workspace: String, localMachine: String, localHolds: (String) -> Bool) -> Bool {
        if contains(Self.settingsKey(machine: machine, workspace: workspace, localMachine: localMachine)) { return true }
        return machine != localMachine && contains(workspace) && !localHolds(workspace)
    }

    /// `mutes` for the workspaces of `machine`: what a section's row mapping asks for each of its rows.
    public func reader(machine: String, localMachine: String, localHolds: @escaping (String) -> Bool) -> (String) -> Bool {
        { [self] workspace in mutes(machine: machine, workspace: workspace, localMachine: localMachine, localHolds: localHolds) }
    }

    /// Matches `NotificationWorkspaceKey.settingsKey(machine:workspace:localMachine:)`: bare for
    /// local workspaces, base64-qualified for remote ones.
    private nonisolated static func settingsKey(machine: String, workspace: String, localMachine: String) -> String {
        guard machine != localMachine else { return workspace }
        return "machine:\(Data(machine.utf8).base64EncodedString()):workspace:\(Data(workspace.utf8).base64EncodedString())"
    }
}

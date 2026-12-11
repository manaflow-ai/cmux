public import CmuxNextCloud
public import CmuxNextDaemon
import Foundation

/// One Cloud environment a Space can run its workspaces from: its id and name in `cloud.environment.list`.
public struct CloudEnvironmentName: Sendable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A Cloud Space's calls through the cmux Cloud app (`cloud.*` app ops, the same ones the Cloud page and
/// Settings > Accounts > Cloud Environments use): the environments a Space can pick, and why a new workspace
/// in a Cloud Space cannot start now.
public struct CloudSpaceComputer: Sendable {
    let op: CloudAppOp

    public init(op: @escaping CloudAppOp) {
        self.op = op
    }

    /// The team's environments, in the list's order. An entry with no id is left out; one with no name shows its id.
    public func environments() async throws -> [CloudEnvironmentName] {
        let answer = try await op("cloud.environment.list", .object([:]), nil, .script)
        return (answer["environments"]?.arrayValue ?? []).compactMap { entry in
            guard let id = entry["id"]?.stringValue, !id.isEmpty else { return nil }
            let name = entry["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? id
            return CloudEnvironmentName(id: id, name: name)
        }
    }

    /// Why New Workspace in a Cloud Space is refused now (S26), with the action that fixes it where one exists:
    /// signed out asks to sign in (the refusal offers Sign In), Cloud off says why, and a script or agent is refused
    /// because a new machine spends money (only the person's own New Workspace boots one). Nil: the person's New
    /// Workspace boots a new machine (``CloudSpaceMachines``). It never opens the workspace on this Mac.
    @MainActor
    public func newWorkspaceRefusal(signedIn: Bool, unavailableReason: String?, byPerson: Bool) -> String? {
        if let unavailableReason { return unavailableReason }
        if !signedIn { return CloudStrings.signInFirst }
        return byPerson ? nil : CloudStrings.spaceBootNeedsPerson
    }
}

extension CloudStrings {
    /// New Workspace in a Cloud Space from a script, the CLI or an agent: a new machine spends money.
    public static var spaceBootNeedsPerson: String {
        String(localized: "cloud.space.bootNeedsPerson",
               defaultValue: "Only you can start a new cmux Cloud machine. Press New Workspace in this Space.",
               table: "Cloud", bundle: .localizedModule)
    }

    /// The home daemon does not keep which workspace owns a Cloud machine (`personal-workspace-machine-v1`).
    public static var spaceNeedsDaemonUpdate: String {
        String(localized: "cloud.space.needsDaemonUpdate",
               defaultValue: "This Mac’s cmux service is too old to keep a workspace’s Cloud machine. Quit and reopen cmux to update it.",
               table: "Cloud", bundle: .localizedModule)
    }

    /// The second line of a new workspace's row while its Cloud machine starts.
    public static var spaceStarting: String {
        String(localized: "cloud.space.starting", defaultValue: "Starting…", table: "Cloud", bundle: .localizedModule)
    }

    /// The question before the owning workspace's delete also deletes its Cloud machine.
    public static func spaceDeleteTitle(_ workspace: String) -> String {
        String(format: String(localized: "cloud.space.deleteTitle", defaultValue: "Delete the cmux Cloud machine of “%@”?",
                              table: "Cloud", bundle: .localizedModule), workspace)
    }

    public static var spaceDeleteMessage: String {
        String(localized: "cloud.space.deleteMessage",
               defaultValue: "The machine and its files are deleted. You can’t undo this.", table: "Cloud", bundle: .localizedModule)
    }

    public static var spaceDeleteConfirm: String {
        String(localized: "cloud.space.deleteConfirm", defaultValue: "Delete Machine", table: "Cloud", bundle: .localizedModule)
    }
}

extension DaemonConnection {
    /// Clears `space`'s Cloud computer (`defaults.computer`) and keeps its terminal defaults, when it has one: a space
    /// bound to This Mac or an SSH host has only that computer.
    func clearSpaceComputer(_ space: ProfileID) async throws {
        guard var defaults = try await listPersonal().profiles.first(where: { $0.id == space })?.defaults,
              defaults.computer != nil else { return }
        defaults.computer = nil
        _ = try await updateProfile(space, defaults: defaults.isUnset ? .clear : .set(defaults))
    }
}

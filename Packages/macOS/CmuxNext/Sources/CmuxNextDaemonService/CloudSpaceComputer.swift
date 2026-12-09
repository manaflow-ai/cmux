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
    /// signed out asks to sign in (the refusal offers Sign In), Cloud off says why. Signed in, this version has no
    /// way to attach a workspace to a new Cloud machine, so it says that; it never opens the workspace on this Mac.
    @MainActor
    public func newWorkspaceRefusal(signedIn: Bool, unavailableReason: String?) -> String {
        if let unavailableReason { return unavailableReason }
        if !signedIn { return CloudStrings.signInFirst }
        return CloudStrings.spaceMachinesUnavailable
    }
}

extension CloudStrings {
    /// A Cloud Space's New Workspace, signed in, in a version that cannot attach a workspace to a new machine.
    public static var spaceMachinesUnavailable: String {
        String(localized: "cloud.space.machinesUnavailable",
               defaultValue: "This version of cmux can’t open a workspace on a new Cloud machine yet. Use a Space on This Mac or on a remote host for now.",
               table: "Cloud", bundle: .localizedModule)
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

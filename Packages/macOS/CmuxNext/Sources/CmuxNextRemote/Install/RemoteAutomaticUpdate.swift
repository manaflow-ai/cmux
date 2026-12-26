public import Foundation

/// What the app does about a machine's own cmux-tui by itself.
public enum RemoteAutomaticUpdate: Hashable, Sendable {
    /// Not older than the app's.
    case none
    /// The machine did not say which build it runs.
    case unreadable
    /// Older, and left to the person (Update available): another client holds its agent daemon's key.
    case offer
    /// Older, on a Mac that runs the cmux app: the person there updates it (``RemoteAppMac``).
    case leftToThatMac
    /// Older and free to update; its `build_identity` (empty when it names none).
    case install(String)
}

extension SSHHost {
    /// The automatic update this machine may get now: ``updateCheck(binary:environment:)``, then
    /// ``RemoteAppMac``, then ``RemoteAgentDaemonStatus/mayUpdateAutomatically(_:ownInstance:environment:)``.
    @concurrent public func automaticUpdate(binary: URL, ownInstance: String?, environment: [String: String]) async -> RemoteAutomaticUpdate {
        guard let (probe, answer) = await updateCheck(binary: binary, environment: environment) else { return .unreadable }
        guard answer.need == "older" else { return .none }
        guard let appRuns = await RemoteAppMac.answers(self, environment: environment) else { return .unreadable }
        if appRuns { return .leftToThatMac }
        guard await RemoteAgentDaemonStatus.mayUpdateAutomatically(self, ownInstance: ownInstance, environment: environment) else { return .offer }
        return .install(probe.buildIdentity ?? "")
    }
}

public import Foundation
public import CmuxNextDaemon

/// Launch-boundary checks for the daemon's sibling app host.
public struct DaemonAppHostLaunchSupport {
    public init() {}
    /// Checks the sibling app host without making the launch actor perform a blocking filesystem call.
    @concurrent public nonisolated static func available(beside binary: URL) async -> Bool {
        let appHost = binary.deletingLastPathComponent().appending(path: "cmux-app-host", directoryHint: .notDirectory)
        return FileManager.checked.fileExists(atPath: appHost.path)
    }

    public nonisolated static func decision(running identity: DaemonIdentity, bundled: DaemonBuildStamp?, appHostExpected: Bool) -> DaemonVersionDecision {
        guard let bundled else { return .keep("bundled build unknown") }
        let decision = DaemonLauncher.launchDecision(running: identity, bundled: bundled)
        guard appHostExpected, case .keep = decision, !identity.supports("apps-v1") else { return decision }
        let from = identity.buildID ?? identity.buildCommit ?? "unknown"
        let to = bundled.id ?? bundled.commit ?? "unknown"
        return .restart(running: "\(from) (app host missing)", bundled: to)
    }

    public nonisolated static func decision(running identity: DaemonIdentity, bundled: DaemonBuildStamp?, binary: URL,
                                           bundledBinary: Bool) async -> DaemonVersionDecision {
        let appHostExpected = bundledBinary ? await available(beside: binary) : false
        return decision(running: identity, bundled: bundled,
                        appHostExpected: appHostExpected)
    }
}

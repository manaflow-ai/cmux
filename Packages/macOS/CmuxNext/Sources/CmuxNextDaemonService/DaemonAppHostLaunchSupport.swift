import Foundation
import CmuxNextDaemon

/// Launch-boundary checks for the daemon's sibling app host.
public enum DaemonAppHostLaunchSupport {
    public nonisolated static func available(beside binary: URL) -> Bool {
        FileManager.checked.fileExists(
            atPath: binary.deletingLastPathComponent().appendingPathComponent("cmux-app-host", isDirectory: false).path)
    }

    public nonisolated static func decision(running identity: DaemonIdentity, bundled: DaemonBuildStamp?, appHostExpected: Bool) -> DaemonVersionDecision {
        guard let bundled else { return .keep("bundled build unknown") }
        let decision = DaemonLauncher.launchDecision(running: identity, bundled: bundled)
        guard appHostExpected, case .keep = decision, !identity.supports("apps-v1") else { return decision }
        let from = identity.buildID ?? identity.buildCommit ?? "unknown"
        let to = bundled.id ?? bundled.commit ?? "unknown"
        return .restart(running: "\(from) (app host missing)", bundled: to)
    }
}

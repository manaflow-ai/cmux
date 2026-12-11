public import CmuxNextCloud
import CmuxNextDaemon
import Foundation
import os

/// The Cloud app server (`cmux/cloud`) as the link source of Cloud machine
/// sessions (contract 2.3, C13b): its ops go through `apps-run` on the local
/// daemon, and its `cloud.link.changed` events come back on the same
/// connection as `apps-server-event`.
public enum CloudAppLinks {
    private nonisolated static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud")

    /// Subscribes `local`'s connection to app events again: the daemon sends
    /// them only to a connection that sent an `apps-` request, and a
    /// reconnected local connection is a new client.
    public static func resubscribe(local: DaemonService) async {
        guard let connection = local.connection else { return }
        _ = try? await connection.request(AppsTerminalLinksRequest())
    }

    /// The text a session shows after its link ended: what failed, then the
    /// next step ("click Connect"; v1 does not reconnect by itself). A
    /// failed check's own words stay in the log (``logEnded(_:)``).
    public static func endedMessage(_ error: any Error) -> String {
        switch error as? CloudLinkError {
        case .revoked?: CloudStrings.linkRevoked
        case .disconnected?, nil: CloudLinkError.droppedReason(error).map(CloudStrings.linkDisconnected(because:)) ?? CloudStrings.linkDisconnected
        case .helperNotRunning?: CloudStrings.linkHelperNotRunning
        case .openDirectory(let path, let parent)?: CloudStrings.linkOpenDirectory(path, fix: CloudLinkError.chmodFix(path: path, parent: parent))
        case .unsafeSocket?, .invalidAnswer?: CloudStrings.linkCheckFailed
        case .notUp(let state)?: CloudStrings.linkNotReady(state)
        // A bare code (`cmux.cloud.x`) stays in the log (``logEnded(_:)``), never the sentence.
        case .failed(_, let message)?, .helperRefused(_, let message)?:
            message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? CloudStrings.linkFailedNoDetail : CloudStrings.linkFailed(message)
        case .unsupported?: CloudStrings.linkUnsupported
        }
    }

    /// Logs why a link ended, with the details ``endedMessage(_:)`` leaves out (error level: a shipped build keeps no info).
    public static func logEnded(_ error: any Error) {
        logger.error("cloud link ended: \(String(describing: error), privacy: .public)")
    }

    /// Runs Cloud app ops on `local`'s current connection (``CloudAppOpRunner``).
    public static func ops(local: DaemonService) -> CloudAppOp { CloudAppOpRunner { await local.connection }.op }
}

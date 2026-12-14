public import CmuxNextDaemon
import os

/// Runs fenced layout size writes and classifies stale-layout-revision rejections cleanly.
@MainActor
public struct LayoutSizeWrite {
    public init() {}
    /// Runs a fenced layout size write (`set-split-ratio`, `set-viewport-pane-width`, `set-layout-sizes`).
    /// A typed `stale-layout-revision` rejection returns `false` quietly (no error log or failure HUD) so the
    /// caller drops its stale local override cleanly without flashing an error.
    @discardableResult
    public static func run(_ label: String, on daemon: DaemonService, _ body: DaemonCommandBody) async -> Bool {
        let ticket = daemon.openTicket(label)
        guard let connection = daemon.connection else {
            daemon.logCommandFailure(label, error: DaemonError.notConnected)
            await daemon.closeTicket(ticket, label: label, error: DaemonError.notConnected)
            return false
        }
        do {
            try await body(connection)
            await daemon.closeTicket(ticket, label: label, error: nil, replying: connection)
            return true
        } catch let error as DaemonError where error.isStaleLayoutRevision {
            daemon.logger.debug("\(label, privacy: .public) dropped stale layout revision: \(String(describing: error), privacy: .public)")
            await daemon.closeTicket(ticket, label: label, error: nil, replying: connection)
            return false
        } catch {
            daemon.logCommandFailure(label, error: error)
            await daemon.closeTicket(ticket, label: label, error: error)
            return false
        }
    }

    static func finishRejected(_ label: String, error: any Error, ticket: CommandTicket?,
                               connection: DaemonConnection?, on daemon: DaemonService) async {
        if let daemonError = error as? DaemonError, daemonError.isStaleRowLayout {
            daemon.logger.debug("\(label, privacy: .public) dropped stale layout revision: \(String(describing: error), privacy: .public)")
            await daemon.closeTicket(ticket, label: label, error: nil, replying: connection)
        } else {
            daemon.logger.error("\(label, privacy: .public) rejected: \(String(describing: error), privacy: .public)")
            await daemon.closeTicket(ticket, label: label, error: error)
        }
    }
}

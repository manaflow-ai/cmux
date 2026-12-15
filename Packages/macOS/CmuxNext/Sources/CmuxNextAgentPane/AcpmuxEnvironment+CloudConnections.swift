public import CmuxNextCloud
public import Foundation
import os

extension AcpmuxEnvironment {
    /// This Mac's connections in order (`_acpmux/connections`, cmux-tui/docs/model-connections.md),
    /// for ``CloudSetup`` readiness; nil when no daemon answers or it predates the method. Never
    /// starts a daemon.
    fileprivate nonisolated func cloudConnections(deadline: Duration?) async -> [CloudSetup.Connection]? {
        guard let result = try? await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/connections", deadline: deadline),
              let rows = result["connections"] as? [[String: Any]] else { return nil }
        return rows.compactMap(CloudSetup.Connection.init(json:))
    }
}

extension AcpmuxHost {
    /// How long the read waits for acpmux to be ready (``readyEnvironment()``).
    nonisolated static let cloudConnectionsReadyWait: Duration = .seconds(30)
    /// The read's own deadline once acpmux is ready.
    nonisolated static let cloudConnectionsReadDeadline: Duration = .seconds(10)

    /// Joins the Settings startup path, then reads this Mac's model connections. Cancellation ends
    /// only this caller's wait on shared daemon startup.
    public func readyCloudConnections() async -> [CloudSetup.Connection]? {
        let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")
        let began = ContinuousClock.now
        let environment: AcpmuxEnvironment
        do {
            environment = try await withAgentPaneDeadline(Self.cloudConnectionsReadyWait, label: "cloud connections ready") {
                try await self.readyEnvironment()
            }
        } catch {
            logger.error("cloud connections unread: acpmux not ready after \(began.duration(to: .now), privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
        let read = try? await withAgentPaneDeadline(Self.cloudConnectionsReadDeadline, label: "cloud connections") {
            await environment.cloudConnections(deadline: nil)
        }
        if read == nil {
            logger.error("cloud connections unread: the read failed or missed its deadline after \(began.duration(to: .now), privacy: .public)")
        }
        return read
    }
}

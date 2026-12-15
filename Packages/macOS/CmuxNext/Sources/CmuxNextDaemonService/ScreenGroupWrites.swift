public import CmuxNextDaemon
import Foundation

/// Daemon write helpers for screen groups (`screen-groups-v1`): v2 state operations with
/// idempotency keys when the daemon serves `state-resources-v1`, falling back to raw commands.
@MainActor
public struct ScreenGroupWrites {
    public init() {}
    public static func change(_ label: String, _ state: ScreenGroupStateClient.Operation?, daemon: DaemonService,
                              raw: @escaping DaemonCommandBody) {
        guard let state, daemon.supports(DaemonCapability.stateResources.rawValue) else { return daemon.send(label, raw) }
        let key = idempotencyKey(label)
        daemon.send(label) { _ = try await ScreenGroupStateClient(connection: $0).send(state, idempotencyKey: key) }
    }

    /// Removes `screens` from their screen group; when a single screen was dragged to a specific
    /// `index`, follows up with `moveScreen` on the same connection so it settles where dropped.
    public static func remove(_ screens: [ScreenModel], movingTo index: Int? = nil, daemon: DaemonService) {
        let handles = screens.map(\.handle)
        guard let index, let screen = screens.first, screens.count == 1 else {
            return change("remove-screens-from-screen-group", stateIDs(screens).map { .removeScreens($0) }, daemon: daemon) {
                _ = try await $0.removeScreensFromGroup(handles)
            }
        }
        let state = stateIDs(screens).map { ScreenGroupStateClient.Operation.removeScreens($0) }
        let key = (state != nil && daemon.supports(DaemonCapability.stateResources.rawValue)) ? idempotencyKey("remove-screens-from-screen-group") : nil
        let moveHandle = screen.handle
        let moveResource = daemon.supports(DaemonCapability.stateResources.rawValue) ? screen.resourceID : nil
        daemon.send("remove-screens-from-screen-group") { connection in
            if let state, let key {
                _ = try await ScreenGroupStateClient(connection: connection).send(state, idempotencyKey: key)
            } else {
                _ = try await connection.removeScreensFromGroup(handles)
            }
            if let moveResource {
                try await connection.state.moveScreen(moveResource, to: index)
            } else {
                _ = try await connection.moveScreen(moveHandle, to: index)
            }
        }
    }

    public static func stateIDs(_ screens: [ScreenModel]) -> [String]? {
        let ids = screens.compactMap { $0.resourceID?.rawValue }
        return ids.count == screens.count ? ids : nil
    }

    public static func idempotencyKey(_ label: String) -> String {
        "cmux-next-\(label)-\(UUID().uuidString.lowercased())"
    }
}

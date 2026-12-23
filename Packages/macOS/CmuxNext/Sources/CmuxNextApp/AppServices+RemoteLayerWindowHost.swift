import CmuxNextDaemon
import CmuxNextRemoteLayerPane

// Helper apps that fill a window (`RemoteLayerWindows`): one-line forwards; the rest are `WindowHomeHost`'s.
extension AppServices: RemoteLayerWindowHost {
    var helperWindowDaemon: any DaemonServiceEndpoint { daemon }
    var helperWindows: [String] { windows.controllersActingFirst.map(\.state.id) }
    func helperWindowIsIncognito(_ window: String) -> Bool { windows.isIncognito(window: window) }
    func helperWindowCreate(_ key: WorkspaceKey, name: String, on connection: DaemonConnection, firstTab: (WorkspaceMutationResult) async throws -> String) async throws -> String { try await WorkspaceCreation.createWithFirstTab(key, name: name, nameSource: .user, on: connection, repair: emptyWorkspaces, firstTab: firstTab) }
    func helperWindowCreateFailed(_ workspace: String, _ error: any Error) { _ = windows.createFailed(workspace, error) }
    func helperWindowAdopt(_ id: String, key: String) { pages.track(id, key: key, in: daemon.store, window: nil) }
    func helperWindowLoad(_ tab: TabModel) { _ = pages.view(forStoreTab: tab, in: daemon.store, local: true, window: nil) }
}

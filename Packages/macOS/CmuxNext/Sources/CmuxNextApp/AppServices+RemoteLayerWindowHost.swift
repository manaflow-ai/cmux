import CmuxNextDaemon
import CmuxNextRemoteLayerPane

// Helper apps that fill a window (`RemoteLayerWindows`): one-line forwards; the rest are `WindowHomeHost`'s.
extension AppServices: RemoteLayerWindowHost {
    var helperWindowDaemon: any DaemonServiceEndpoint { daemon }
    var helperWindowTarget: String? { ([windows.active].compactMap { $0 } + windows.controllersActingFirst).first { !windows.isIncognito(window: $0.state.id) }?.state.id }
    func helperWindowCreate(_ key: WorkspaceKey, name: String, on connection: DaemonConnection, firstTab: (WorkspaceMutationResult) async throws -> String) async throws -> String { try await WorkspaceCreation.createWithFirstTab(key, name: name, nameSource: .user, on: connection, repair: emptyWorkspaces, firstTab: firstTab) }
    func helperWindowCreateFailed(_ workspace: String, _ error: any Error) { _ = windows.createFailed(workspace, error) }
    func helperWindowAdopt(_ id: String, key: String) { pages.adopt(id, key: key, in: daemon.store) }
    func helperWindowLoad(_ tab: TabModel) { _ = pages.view(forStoreTab: tab, in: daemon.store, local: true, window: nil) }
    func helperWindowShow(_ workspace: String, in window: String) { windows.controllers.first { $0.state.id == window }?.leaveTopPage(); windows.show(workspaceID: workspace, inWindow: window) }
}

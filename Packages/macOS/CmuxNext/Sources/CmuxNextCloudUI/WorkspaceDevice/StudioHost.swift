package import CmuxNextDaemon

/// The device owns identities, drafts and transport. All window membership,
/// focus, prewarming and terminal surface lifetimes stay with the workbench.
@MainActor
package protocol StudioHost: AnyObject {
    var workspaceDeviceEnabled: Bool { get }
    var canWarmWorkspace: Bool { get }
    var focusedDeviceTab: String? { get }
    var focusedDevicePane: String? { get }
    func deviceWindow(_ id: String?) -> StudioWindow?
    func deviceWindowID(for workspace: String) -> String?
    func deviceLocalWorkspace()
    func refuseDeviceAction(_ message: String)
    func showDeviceWorkspace(_ id: String, in window: String?, focus: Bool, terminal: Bool, publish: () -> Void)
    func showDeviceTab(_ id: String, in pane: String, workspace: String?)
    func didCloseDeviceTabs(_ tabs: Set<String>, workspace: String, window: String?, token: String, entire: Bool)
    func refreshDeviceWindows(closed: Set<String>)
    func prepareDeviceWorkspace(_ model: WorkspaceModel)
    func releaseDeviceWorkspace(_ model: WorkspaceModel)
    func releaseDeviceTerminal(_ key: String)
}

package struct StudioWindow {
    let id: String
    let workspace: String?
    let incognito: Bool
    let local: Bool
    let cloud: Bool
    package init(id: String, workspace: String?, incognito: Bool, local: Bool, cloud: Bool) {
        self.id = id
        self.workspace = workspace
        self.incognito = incognito
        self.local = local
        self.cloud = cloud
    }
}

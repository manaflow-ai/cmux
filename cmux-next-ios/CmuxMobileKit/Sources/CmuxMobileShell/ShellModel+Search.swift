#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces

extension ShellModel {
    /// A Search tab result was tapped: the workspace opens on Workspaces, as a tap on its
    /// Workspaces row opens it (`WorkspacesList.openWorkspace`): a needs-you workspace on its
    /// waiting agent, its "Done" cleared, its Mac linked. An offline Mac's workspace does not
    /// open; a toast says why. The query stays, so Search shows the same results on return.
    func openSearchResult(_ workspace: Workspace, status: WorkspaceStatus) {
        if status == .offline {
            let mac = store.teams.flatMap(\.macs).first { $0.id == workspace.macID }
            toast = CmuxMobileToast(symbol: "desktopcomputer", text: "\(mac?.name ?? "Its Mac") is offline")
            return
        }
        if status == .needsYou, let waiting = workspace.agentTab(for: .needsYou) {
            store.requestOpen(tabID: waiting.id, in: workspace.id)
        }
        store.markSeen(workspace.id)
        route(toWorkspace: workspace)
        if let live, store.teams.flatMap(\.macs).contains(where: { $0.id == workspace.macID && $0.isOnline }) {
            live.select(macID: workspace.macID)
        }
    }
}
#endif

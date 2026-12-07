import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextSidebar
import CmuxNextSidebarRowKeys
import CmuxNextTabs

// The sidebar row changes' wiring (CmuxNextSidebarRowKeys' SidebarRowKeysHost: `wireRowKeys`, `rowSinks`, the shared
// row inputs, `sidebarPerf`): one-line forwards to the App's owners.
extension AppServices: SidebarRowKeysHost {
    var rowDaemons: [DaemonService] { machines.daemons }
    var rowWindowRegistry: WindowRegistryStore { windows.registry }
    var rowWindowSelections: [String: TabSelectionMemory] { windows.states.mapValues(\.selection) }
    var rowFeeds: [SidebarRowFeed] { windows.controllers.map(\.sidebar.rowFeed) }
    var iconImageRows: WorkspaceRowChanges { IconAssetImages.shared.rows }
    func setIconImageRows(_ rows: WorkspaceRowChanges) { IconAssetImages.shared.rows = rows }
    var frontedChats: CloudFrontedChats { agentTabs.frontedChats }
    var madeFrontedChats: CloudFrontedChats? { madeAgentTabs?.frontedChats }
    var madeTerminalChat: TerminalChatTabs? { madeAgentTabs?.terminalChat }
    var madePageTabs: NewTabPageIDs? { madeAgentTabs?.pageTabs }
    var madeUnsentDrafts: AgentUnsentDrafts? { madeAgentTabs?.unsentDrafts }
    func madeTabResolved(_ id: String) -> String? { madeAgentTabs?.resolve(id) }
    func readRowMachines() { _ = (machines.cloud, machines.ssh, machines.servers) }
    func readRowBrowserProfiles() { _ = browserProfiles.book }
    func readRowHome() { _ = (home.conversations, home.chiefNames, home.cloudChiefs, home.chiefFaces) }
}

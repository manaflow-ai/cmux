import AppKit
import CmuxNextActions
import CmuxNextResources
import CmuxNextSidebar

// The memory pressure notice (CMUX-1240, CmuxNextResources): one-line forwards to the App's owners.
extension AppServices: MemoryPressureToastHost {
    var memoryResourceSource: any ResourceSampleSource { resources }
    var memoryLocalDaemonPIDs: Set<Int32> { taskManager.source.localDaemonPIDs }
    var memoryToastWindow: NSWindow? { windows.active?.window ?? windows.controllers.first?.window }
    func memoryAsk(_ n: MemoryPressureNotice) async -> String?? { guard windows.active?.state.sidebarHidden == false else { return nil }; return .some(await machineAsks.choose(SidebarNoticeCard(id: n.id, symbol: "memorychip", title: n.title, detail: n.detail, lines: n.lines, actions: n.actions.map { SidebarNoticeCard.Action(id: $0.id, title: $0.title, prominent: $0.prominent) }, dismissLabel: n.dismissLabel), yields: true)) }
    func memoryWorkspaceName(ofTab tabID: String) -> String? { workspaceID(ofTab: tabID).flatMap(workspace(id:)).map(shownWorkspaceName) }
    func memoryRevealTab(_ tabID: String) { _ = registry.perform("tab.focus", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: tabID))) }
}

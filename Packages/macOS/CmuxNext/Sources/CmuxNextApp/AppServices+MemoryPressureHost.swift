import AppKit
import CmuxNextActions
import CmuxNextResources

// The memory pressure toast (CMUX-1240, CmuxNextResources): one-line forwards to the App's owners.
extension AppServices: MemoryPressureToastHost {
    var memoryResourceSource: any ResourceSampleSource { resources }
    var memoryLocalDaemonPIDs: Set<Int32> { taskManager.source.localDaemonPIDs }
    var memoryToastWindow: NSWindow? { windows.active?.window ?? windows.controllers.first?.window }
    func memoryWorkspaceName(ofTab tabID: String) -> String? { workspaceID(ofTab: tabID).flatMap(workspace(id:)).map(shownWorkspaceName) }
    func memoryRevealTab(_ tabID: String) { _ = registry.perform("tab.focus", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: tabID))) }
}

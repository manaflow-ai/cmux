import AppKit
import CmuxNextBridge
import CmuxNextDesign
import CmuxNextSidebar

// Auto-archive (plans/cmux-next/auto-archive-DESIGN.md): one-line forwards to the App's owners.
extension AppServices: AutoArchiveHost {
    func autoArchiveCandidates() -> [AutoArchivePlanner.Candidate] { AutoArchiveCandidates(stores: machines.daemons.map(\.store), title: shownWorkspaceName).candidates(placed: sidebarDoc.store?.shown?.items ?? [:]) }
    func autoArchiveShownWorkspaces() -> Set<String> { Set(windows.controllers.flatMap { [$0.state.workspaceID, $0.state.stageWorkspaceID].compactMap(\.self) + Array($0.state.dockedWorkspaceIDs) }) }
    func autoArchivePolicy() -> AutoArchivePolicy { AutoArchivePolicy(styleName: settings?.snapshot.autoArchive.style.rawValue, idleDays: settings?.snapshot.autoArchive.idleDays) }
    func autoArchiveAsk(_ card: SidebarNoticeCard) async -> String? { await machineAsks.choose(card) }
    func autoArchiveSetStyle(_ style: AutoArchivePolicy.Style) async { try? await settings?.setAutoArchiveStyle(named: style.rawValue) }
    func autoArchiveItem(workspace id: String) -> String? { sidebarDoc.item(workspace: id) }
    func autoArchiveToast(_ message: String, undo: @escaping @MainActor () -> Void) { CmuxToastCenter.shared.showUndo(message, id: "auto-archive", in: windows.active?.window ?? NSApp?.mainWindow, undo: undo) }
}

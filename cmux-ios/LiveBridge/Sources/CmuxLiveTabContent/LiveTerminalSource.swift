import CmuxLiveBridge
import CmuxMobileArtifacts
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTerminal
import Foundation

/// Terminal tabs of the signed-in account's Macs, over the old live layer.
///
/// Every answer is asked of the account signed in now (`access`), so one source serves the app
/// through sign-outs and account switches.
@MainActor
final class LiveTerminalSource: TerminalSource {
    private let access: @MainActor () -> TabContentAccess?
    private var outputHandler: (@MainActor (String?, String) -> Void)?
    /// The account's door the output handler is registered with.
    private weak var listeningTo: TabContentAccess?

    init(access: @escaping @MainActor () -> TabContentAccess?) {
        self.access = access
    }

    /// The signed-in account's door to the old layer, listening for its Macs' output.
    private var current: TabContentAccess? {
        guard let current = access() else { return nil }
        if listeningTo !== current, let outputHandler {
            listeningTo = current
            current.observeOutput(self, outputHandler)
        }
        return current
    }

    var accountID: String? { current?.accountID }
    var servesMacs: Bool { current?.coordinator != nil }
    var demo: TerminalDemo? { current?.isReviewDemo == true ? .settled : nil }
    var sessionsRevision: Int { current?.store.workspacesRevision ?? 0 }

    func ref(_ tab: WorkspaceTab, in workspace: Workspace) -> TerminalRef {
        guard let old = current?.terminal(tab.id, in: workspace) else { return TerminalRef(tabID: tab.id, macID: workspace.macID) }
        return TerminalRef(tabID: old.tabID, macID: old.macID)
    }

    func session(_ ref: TerminalRef, title: String) -> (any TerminalSession)? {
        current?.coordinator?.terminalSession(tabID: ref.tabID, programName: title, macID: ref.macID)
    }

    func hasSession(_ ref: TerminalRef) -> Bool {
        current?.coordinator?.hasLiveSession(tabID: ref.tabID, macID: ref.macID) ?? false
    }

    func screenText(_ ref: TerminalRef) async -> String? {
        await current?.coordinator?.terminalScreenText(tabID: ref.tabID, macID: ref.macID)
    }

    func artifactSource(_ ref: TerminalRef) -> (any ArtifactSource)? {
        current?.coordinator?.terminalArtifactSource(tabID: ref.tabID, macID: ref.macID)
    }

    func uploader(_ ref: TerminalRef) -> TerminalUploader? {
        current?.coordinator?.terminalUploader(tabID: ref.tabID, macID: ref.macID)
    }

    func attachmentSender(_ ref: TerminalRef) -> (any TerminalAttachmentSending)? {
        guard let coordinator = current?.coordinator else { return nil }
        return EngineAttachmentSender { [weak coordinator] in
            coordinator?.terminalAttachmentDestination(tabID: ref.tabID, macID: ref.macID)
        }
    }

    func uploadDirectory(_ ref: TerminalRef) -> String? {
        current?.coordinator?.terminalDirectory(tabID: ref.tabID, macID: ref.macID)
    }

    func isLinkUp(macID: String) -> Bool {
        current?.store.macConnection[macID].map { $0 == .connected } ?? true
    }

    func reconnect(macID: String) {
        current?.coordinator?.retry(macID: macID)
    }

    func shellEnded(_ tab: WorkspaceTab, in workspace: Workspace) -> Bool {
        current?.oldTab(tab.id, in: workspace)?.hasEndedShell ?? false
    }

    func canEditTabs(in workspace: Workspace) -> Bool {
        current?.canEditTabs(in: workspace) ?? false
    }

    func restartShell(_ tab: WorkspaceTab, in workspace: Workspace) async -> String? {
        guard let current else { return "not connected" }
        return await current.restartShell(tab.id, in: workspace)
    }

    var sizing: (any TerminalSizingService)? { current?.coordinator }

    func observeOutput(_ handler: @escaping @MainActor (String?, String) -> Void) {
        outputHandler = handler
        listeningTo = nil
        _ = current
    }
}

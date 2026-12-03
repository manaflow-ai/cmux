import CmuxMobileArtifacts
import CmuxMobileModel
import CmuxMobileTerminal
import Foundation

/// Terminal tabs on sample data: every terminal is the old app's scripted shell (a canned `ls`,
/// `git log` and a prompt that answers what is typed), so the screen can be shown and shot
/// without a Mac. Nothing is read from or sent to a Mac, and no frame is kept on disk.
@MainActor
final class DemoTerminalSource: TerminalSource {
    let accountID: String? = nil
    let servesMacs = false
    let demo: TerminalDemo? = .scripted
    let sessionsRevision = 0

    func ref(_ tab: WorkspaceTab, in workspace: Workspace) -> TerminalRef {
        TerminalRef(tabID: tab.id, macID: workspace.macID)
    }

    func session(_ ref: TerminalRef, title: String) -> (any TerminalSession)? { nil }
    func hasSession(_ ref: TerminalRef) -> Bool { false }
    func screenText(_ ref: TerminalRef) async -> String? { nil }
    func artifactSource(_ ref: TerminalRef) -> (any ArtifactSource)? { nil }
    func uploader(_ ref: TerminalRef) -> TerminalUploader? { nil }
    func attachmentSender(_ ref: TerminalRef) -> (any TerminalAttachmentSending)? { nil }
    func uploadDirectory(_ ref: TerminalRef) -> String? { nil }
    func isLinkUp(macID: String) -> Bool { true }
    func reconnect(macID: String) {}
    func shellEnded(_ tab: WorkspaceTab, in workspace: Workspace) -> Bool { false }
    func canEditTabs(in workspace: Workspace) -> Bool { false }
    func restartShell(_ tab: WorkspaceTab, in workspace: Workspace) async -> String? { nil }
    let sizing: (any TerminalSizingService)? = nil
    func observeOutput(_ handler: @escaping @MainActor (String?, String) -> Void) {}
}

import CmuxMobileArtifacts
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation

/// A terminal tab as the data plane names it: its tab id on its Mac. Tab ids repeat across Macs,
/// so the Mac is always part of the name.
struct TerminalRef: Hashable, Sendable {
    var tabID: String
    var macID: String
}

/// Scripted terminals, for a build or an account with no Mac behind it.
enum TerminalDemo: Sendable {
    /// The scripted shell, typing its opening commands as the old app's sample mode does.
    case scripted
    /// The scripted shell already on its last commands (the App Review demo account).
    case settled
}

/// Sends a terminal attachment to the tab's Mac and returns its path there.
typealias TerminalUploader = @MainActor (LinkUpload.Payload, String) async throws -> String

/// Where terminal tabs get their sessions and everything else they ask of a Mac.
///
/// Two implementations: `LiveTerminalSource` (the account's Macs, over the old live layer) and
/// `DemoTerminalSource` (the scripted shell, for sample data). The hosts, cards and menus are
/// written against this protocol only, so they are the same code on a Mac and on sample data.
@MainActor
protocol TerminalSource: AnyObject, Sendable {
    /// The signed-in account. Kept frames are filed per account; nil keeps none on disk.
    var accountID: String? { get }
    /// Whether sessions come from Macs. False: every terminal is a scripted one or a stand-in.
    var servesMacs: Bool { get }
    /// What a tab without a Mac session runs. Nil: nothing, the page says it is connecting.
    var demo: TerminalDemo? { get }
    /// A number that changes whenever a tab without a session may have one now (a Mac listed its
    /// tabs again). Read under observation.
    var sessionsRevision: Int { get }

    func ref(_ tab: WorkspaceTab, in workspace: Workspace) -> TerminalRef
    /// The tab's session on its Mac; nil while the Mac does not list the tab.
    func session(_ ref: TerminalRef, title: String) -> (any TerminalSession)?
    func hasSession(_ ref: TerminalRef) -> Bool
    /// The Mac's screen of the tab as plain text, for a card. Nil on any failure.
    func screenText(_ ref: TerminalRef) async -> String?
    /// Files and Links, read from the tab's Mac.
    func artifactSource(_ ref: TerminalRef) -> (any ArtifactSource)?
    func uploader(_ ref: TerminalRef) -> TerminalUploader?
    /// The tab's upload queue: attachments start sending when picked.
    func attachmentSender(_ ref: TerminalRef) -> (any TerminalAttachmentSending)?
    /// The folder on the Mac the tab's uploads land in.
    func uploadDirectory(_ ref: TerminalRef) -> String?
    func isLinkUp(macID: String) -> Bool
    /// Tries a Mac's link again (the page's Retry).
    func reconnect(macID: String)
    /// The tab's shell ended on the Mac: the tab is listed, but nothing runs in it.
    func shellEnded(_ tab: WorkspaceTab, in workspace: Workspace) -> Bool
    /// Whether the Mac lets this phone change the workspace's tabs (Restart Shell Here is one).
    func canEditTabs(in workspace: Workspace) -> Bool
    /// The Mac's Restart Shell Here. Nil: the Mac took it. Otherwise its reason, in words.
    func restartShell(_ tab: WorkspaceTab, in workspace: Workspace) async -> String?
    /// The Mac's terminal sizing policy (Connected Devices). Nil: no Mac to ask.
    var sizing: (any TerminalSizingService)? { get }
    /// `handler` hears each terminal a Mac says drew output (tab id and Mac id; a nil tab: any
    /// terminal of that Mac may have).
    func observeOutput(_ handler: @escaping @MainActor (_ tabID: String?, _ macID: String) -> Void)
}

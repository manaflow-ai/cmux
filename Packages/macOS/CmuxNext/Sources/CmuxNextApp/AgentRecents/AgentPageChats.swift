import Foundation
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextAccount
import CmuxNextPages
import CmuxNextTabs

/// The New Tab page's chats. It lists no chat cards (the device chat index is gone until the
/// engine's is ported). Everything opens through the shared Open Chat path (``ChatsOpenCoordinator``): one
/// click a new workspace with the agent pane, Open in Terminal from a row's right-click menu.
/// Every page also gets the saved environments, which only a New Tab page may read or edit
/// (``AgentPaneEnvironmentRequest``), and the new chat folder picker's GitHub section.
@MainActor
final class AgentPageChats {
    /// The Recently Closed section's newest items (NewTabClosed).
    var closed: AgentPaneClosedList = .empty
    private(set) var open: (@MainActor (String) -> Void)?
    private(set) var openInTerminal: (@MainActor (String) -> Void)?
    /// View Only from a row's right-click menu (``ChatsOpenCoordinator/open(_:inTerminal:watch:replacing:)``).
    private(set) var watch: (@MainActor (String) -> Void)?
    /// A row of the New Tab page's chats: the chat opens in that page's tab, which becomes the
    /// chat (`(chat key, page tab key)`, Lawrence 2026-10-11: "like a browser link").
    private(set) var openHere: (@MainActor (String, String) -> Void)?
    /// This Mac's saved environments, one store for every page (AgentTabStore.wired); none in a
    /// run with no state folder, where New Tab pages list none.
    var environments: (any AgentPaneEnvironmentStoring)?
    var gitHub: AgentPaneGitHub? // the new chat folder picker's GitHub section (``AgentPaneGitHub``)

    /// A click on a notification banner `id`: no chat banner exists now, so always false.
    func openNotice(banner id: String) -> Bool { false }

    /// The app quits: no chat notice waits now.
    func stopNotices() {}

    /// Rows and cards open through `opener`; the folder picker's GitHub section reads as the
    /// signed-in account of `services`.
    static func wire(_ tabs: AgentTabStore, services: AppServices, opener: ChatsOpenCoordinator) {
        let chats = tabs.pageChats
        chats.open = { [weak opener] key in opener?.open(key) }
        chats.openInTerminal = { [weak opener] key in opener?.openInTerminal(key) }
        chats.watch = { [weak opener] key in opener?.open(key, watch: true) }
        chats.openHere = { [weak opener] key, page in opener?.open(key, replacing: page) }
        chats.gitHub = .live(CloudGitHubPicker(auth: services.account.auth, identity: services.account.installIdentity)) { LinkRouter.shared.openGitHubConnect($0) }
    }

    /// A new page starts with the closed items, environments and GitHub section.
    func seed(_ view: AgentPaneView) {
        view.recentlyClosed = closed
        view.model.startFolders.environments = environments
        view.useGitHub(gitHub)
    }
}

#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import Foundation

/// Move to Cloud and Bring Back Local from a chat tab's menu (the Mac's agentChat right-click
/// Move items). A chat open here always has a tab on the Mac, which the Mac's move needs; the
/// Chats list offers the same items on each row (AgentChatsScreen.swift).
extension WorkspaceTabsSource {
    /// The chat tab's Move item: Bring Back Local for a chat in the Cloud, else Move to Cloud;
    /// "Moving to Cloud…" (disabled) while a move asked for here has not landed. None when the
    /// Mac's hostd does not move chats (`chat-move-v1`) or the chat is not listed yet.
    func chatMoveItems(_ tab: WorkspaceTab, in workspace: Workspace) -> [TabsKitMenuItem] {
        guard canEditTabs, let chatsBackend, chatsBackend.canMoveAgentChats(on: workspace.macID),
              let chat = chatsBackend.agentChatListing(for: tab, in: workspace) else { return [] }
        chatMoves.settle([chat], at: .now)
        let move = AgentChatMove.offered(for: chat)
        let running = chatMoves[chat.id]
        return [TabsKitMenuItem(id: "chat.move", title: running?.progressTitle ?? move.title,
                                systemImage: (running ?? move).systemImage, isEnabled: running == nil) { [weak self] in
            self?.moveChat(chat, in: workspace)
        }]
    }

    /// Starts the move: marked and said at once (before anything is sent), the Mac's refusal in
    /// its own words. The tab's menu says it is moving until the chat's listing shows it landed.
    @discardableResult
    func moveChat(_ chat: AgentChatListing, in workspace: Workspace) -> Task<Void, Never>? {
        guard let chatsBackend else { return nil }
        let move = AgentChatMove.offered(for: chat)
        guard chatMoves.begin(chat, move, at: .now) else { return nil }
        CmuxMobileTheme.standard.haptics.selection()
        show(move.progressTitle)
        return Task { [weak self] in
            do {
                try await chatsBackend.moveAgentChat(chat, toCloud: move.toCloud, on: workspace.macID)
            } catch {
                self?.chatMoves.clear(chat.id)
                self?.show(error, doing: "move", chat.displayTitle)
            }
        }
    }
}
#endif

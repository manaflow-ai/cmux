#if os(iOS)
import CmuxConversationUI
import CmuxMobileModel
import UIKit

/// Chief's conversations and transcript, for code outside the tab that moves around in them (voice).
@MainActor
public enum ChiefPlaces {
    /// One conversation of the Mac's Home list, and where opening it goes.
    public struct Conversation {
        public let id: String
        public let title: String
        public let preview: String
        public let route: HomeConversationRoute
    }

    /// The Mac's conversations: its other Chiefs, agents, channels and groups, as Chief's "…" menu lists them.
    public static func conversations(feed: MacHomeFeed = .shared, sources: ChiefSources = .shared) -> [Conversation] {
        (feed.rows ?? []).filter { $0.id != sources.mac.conversationID }.map { row in
            Conversation(id: row.id, title: row.title, preview: row.preview,
                         route: .mac(MacConversationRoute(conversationID: row.id, chief: row.chief, title: row.title)))
        }
    }

    /// Scrolls the conversation showing under `root` to its newest message, or to the oldest one loaded.
    public static func scroll(under root: UIViewController, toNewest newest: Bool) -> Bool {
        guard let conversation = conversation(under: root) else { return false }
        conversation.show(newest: newest)
        return true
    }

    /// Scrolls the conversation showing under `root` to its newest message holding `words`.
    public static func show(_ words: String, under root: UIViewController) -> Bool {
        conversation(under: root)?.showMessage(containing: words) ?? false
    }

    /// Opens the info page of the conversation showing under `root`, as a tap on its name does.
    public static func showInfo(under root: UIViewController) -> Bool {
        guard let container = conversation(under: root)?.parent as? ChiefConversationContainer else { return false }
        container.presentSettings()
        return true
    }

    /// Opens Chat Colors… over the conversation showing under `root`. False when it has none.
    public static func showColors(under root: UIViewController) -> Bool {
        guard let container = conversation(under: root)?.parent as? ChiefConversationContainer, container.chatColorsKey != nil else { return false }
        container.presentChatColors()
        return true
    }

    /// Opens New Message, empty, over the Chief tab. False before the tab has shown.
    public static func openNewMessage() -> Bool { newMessage?() ?? false }

    /// The Chief tab's own New Message, set by it as it appears.
    static var newMessage: (() -> Bool)?

    /// Signed out: nothing of the account's Chief tab is kept.
    public static func forget() { newMessage = nil }

    private static func conversation(under root: UIViewController) -> ConversationViewController? {
        var open = [root]
        while let next = open.popLast() {
            if let found = next as? ConversationViewController, found.viewIfLoaded?.window != nil,
               found.view.convert(found.view.bounds, to: nil).intersects(found.view.window?.bounds ?? .zero) { return found }
            open.append(contentsOf: next.children)
        }
        return nil
    }
}
#endif

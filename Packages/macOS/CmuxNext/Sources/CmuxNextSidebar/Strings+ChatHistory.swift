import Foundation

extension Strings {
    /// Earlier chat history section heading.
    static var chatHistoryEarlier: String {
        String(localized: "sidebar.chatHistory.earlier", defaultValue: "Earlier", bundle: .localizedModule)
    }

    /// Earlier chat history tail row: loads the next page of chats.
    static var chatHistoryShowMore: String {
        String(localized: "sidebar.chatHistory.showMore", defaultValue: "Show More", bundle: .localizedModule)
    }

    /// Earlier chat history tail row while acpmux's chat index is still starting.
    static var chatHistoryLoading: String {
        String(localized: "sidebar.chatHistory.loading", defaultValue: "Loading chats…", bundle: .localizedModule)
    }

    /// A history row's right-click menu: keep the chat at the top.
    static var chatHistoryPin: String {
        String(localized: "sidebar.chatHistory.pin", defaultValue: "Pin", bundle: .localizedModule)
    }

    static var chatHistoryUnpin: String {
        String(localized: "sidebar.chatHistory.unpin", defaultValue: "Unpin", bundle: .localizedModule)
    }
}

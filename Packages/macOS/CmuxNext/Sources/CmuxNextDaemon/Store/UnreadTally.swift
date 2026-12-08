/// One record's unread count: its tabs with an unread notification, the conversation ids of
/// the unread conversation tabs among them, and its tabs marked unread or asked about by an agent.
/// Each pane, screen and workspace keeps its own, counted again from its children only when one
/// of them changed.
struct UnreadTally: Equatable {
    /// What one tab adds.
    struct Mark: Equatable {
        /// An unread notification; `conversation` for a conversation tab.
        var unread = false
        var conversation: String?
        /// Marked unread by hand or asked about by an agent: a dot without a notification.
        var flagged = false

        static let none = Mark()
    }

    var tabs = 0
    var conversations: [String: Int] = [:]
    /// Tabs marked unread by hand or asked about by an agent: ``WorkspaceModel/showsUnreadDot``
    /// reads this count, never every tab.
    var flagged = 0

    mutating func add(_ mark: Mark) {
        if mark.flagged { flagged += 1 }
        guard mark.unread else { return }
        tabs += 1
        if let conversation = mark.conversation { conversations[conversation, default: 0] += 1 }
    }

    mutating func add(_ other: UnreadTally) {
        tabs += other.tabs
        flagged += other.flagged
        for (id, count) in other.conversations { conversations[id, default: 0] += count }
    }
}

/// The notification verbs and the history actions (cmux-window-rules `notifications`, `history`).
extension WindowRules {
    /// A verb over the unread tabs.
    public nonisolated enum UnreadVerb: String, Encodable, Sendable {
        case jumpToUnread, markOldestAndJumpNext, markAllRead, readLatest
    }

    /// What an unread verb does: indices into the unread tabs sent.
    public nonisolated struct UnreadPlan: Decodable, Equatable, Sendable {
        /// Acknowledged, in this order.
        public var acknowledge: [Int]
        /// Shown, and its notification opened.
        public var open: Int?
        /// `noUnread`: there is no unread tab.
        public var refusal: String?
    }

    /// What `verb` does with the unread tabs, given each one's notification time (tree order).
    public func unreadPlan(_ verb: UnreadVerb, createdAt: [UInt64?]) -> UnreadPlan? {
        struct Tab: Encodable { var createdAtMs: UInt64? }
        struct Request: Encodable { var verb: UnreadVerb, unread: [Tab] }
        return call("window_notifications_plan", Request(verb: verb, unread: createdAt.map(Tab.init)), as: UnreadPlan.self)
    }

    /// The tab whose agent was prompted last, of `tabs` in tree order (a tie goes to the first in the
    /// tree: `last_prompt` breaks ties by the order it is sent); nil when none was prompted.
    public func lastPrompted<Tab>(_ tabs: [Tab], prompt: (Tab) -> UInt64?) -> Tab? {
        let prompted = tabs.compactMap { tab in prompt(tab).map { (tab, $0) } }
        guard let index = lastPrompt(prompted.map(\.1)), prompted.indices.contains(index) else { return nil }
        return prompted[index].0
    }

    /// The history actions' table.
    public nonisolated struct HistoryActions: Decodable, Equatable, Sendable {
        public nonisolated struct Walk: Decodable, Equatable, Sendable {
            public var action: String
            /// `back`, `forward` or `last`.
            public var direction: String
            /// `nothingBack`, `nothingForward` or `nothingLast`.
            public var nowhere: String
        }

        public nonisolated struct Page: Decodable, Equatable, Sendable {
            public var action: String
            /// `locations`, `closed`, `search` or `commands`.
            public var page: String
        }

        public var walks: [Walk]
        public var pages: [Page]
        /// The actions that open the History page.
        public var historyPage: [String]
    }
}

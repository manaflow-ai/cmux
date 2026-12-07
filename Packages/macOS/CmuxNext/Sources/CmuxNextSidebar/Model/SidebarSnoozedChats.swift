public import Foundation

/// One snoozed chat in the Priority view's Snoozed fold: title, folder, and wake deadline or until-needed.
public nonisolated struct SidebarSnoozedChat: Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var project: String?
    public var until: Date?
    public var untilNeeded: Bool

    public init(id: String, title: String, project: String? = nil, until: Date? = nil, untilNeeded: Bool = false) {
        self.id = id
        self.title = title
        self.project = project
        self.until = until
        self.untilNeeded = untilNeeded
    }
}

/// The Priority view's Snoozed fold: a header "Snoozed (N)" while any chat is snoozed, folded by default.
public nonisolated struct SidebarSnoozedChats: Hashable, Sendable {
    public var count: Int
    public var rows: [SidebarSnoozedChat]
    public var folded: Bool

    public init(count: Int = 0, rows: [SidebarSnoozedChat] = [], folded: Bool = true) {
        self.count = count
        self.rows = folded ? [] : rows
        self.folded = folded
    }

    public var isVisible: Bool { count > 0 }
}

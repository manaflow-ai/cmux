import CmuxNextSettings
public import Foundation

/// One device chat as the New Tab page's cards show it: the acpmux chat index's metadata only
/// (the same source as the sidebar's All chats). Opening goes back to the host by `key`.
public nonisolated struct AgentPaneDeviceChat: Hashable, Sendable {
    /// `harness:sessionId`, the index key `_acpmux/chat_open` takes.
    public var key: String
    public var harness: String
    public var title: String?
    public var updatedAt: Date

    public init(key: String, harness: String, title: String?, updatedAt: Date) {
        self.key = key
        self.harness = harness
        self.title = title
        self.updatedAt = updatedAt
    }

    /// The most chats one push carries (the page shows a few cards).
    public static let maximumPushed = 24

    /// The newest of `chats`, as the page cards take them.
    public static func newest(_ chats: [AcpmuxChat]) -> [AgentPaneDeviceChat] {
        chats.prefix(maximumPushed).map { AgentPaneDeviceChat(key: $0.id, harness: $0.harness, title: $0.title, updatedAt: $0.updatedAt) }
    }

    /// Writes `next` over `cards` when they differ; false when they are the same, so the caller hands nothing to its
    /// pages: a chat index change past the cards then costs one compare, never one per open page (hq#8697).
    public static func replace(_ cards: inout [AgentPaneDeviceChat], with next: [AgentPaneDeviceChat]) -> Bool {
        guard cards != next else { return false }
        cards = next
        return true
    }

    var json: JSONValue {
        var object: [String: JSONValue] = ["key": .string(key), "harness": .string(harness),
                                           "updatedAt": .number((updatedAt.timeIntervalSince1970 * 1000).rounded())]
        if let title { object["title"] = .string(title) }
        return .object(object)
    }
}

extension AgentPageEvent {
    /// The newest device chats for the New Tab page (`deviceChats`).
    public static func deviceChats(_ chats: [AgentPaneDeviceChat]) -> AgentPageEvent {
        AgentPageEvent(kind: "deviceChats", value: .array(chats.prefix(AgentPaneDeviceChat.maximumPushed).map(\.json)))
    }
}

extension AgentPaneDeviceChat {
    /// The chats `view`'s page shows: this Mac's chats, none on a page of another machine (cx-k21v).
    @MainActor static func shown(_ chats: [AgentPaneDeviceChat], in view: AgentPaneView) -> [AgentPaneDeviceChat] {
        view.model.remoteChat ? [] : chats
    }

    /// Owes `view`'s page its device chats: they go once per turn, and only while the pane is seen
    /// (``AgentPaneShownPushes``), as the value of that moment.
    @MainActor static func owe(to view: AgentPaneView) {
        view.shownPushes.push("deviceChats", to: view, newTabOnly: true) { push($0.deviceChats, to: $0) }
    }

    /// Pushes `chats` to `view`'s page (not an AgentPaneView extension: that type is at its size limit).
    @MainActor static func push(_ chats: [AgentPaneDeviceChat], to view: AgentPaneView) {
        let event = AgentPageEvent.deviceChats(shown(chats, in: view))
        view.deliver([event], scripts: ["window.cmuxAcpmuxBridge?.applyDeviceChats?.(\(event.value.compactText));"])
    }
}

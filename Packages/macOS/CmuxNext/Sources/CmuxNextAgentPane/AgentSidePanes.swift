public import CmuxNextAgentPanePlacement

/// Side sessions (`chat.sideChat`: New side chat and the side sessions `/btw` starts;
/// `chat.offer.open`: Session Info's sessions and the transcript's session cards) share one tracker
/// per acpmux chat session. The tracker serializes opens so the app's right-column owner decides
/// each request from the layout that the preceding move produced.
@MainActor
public final class AgentSidePanes {
    private var tabs: [String] = []
    /// Side sessions `/side` opened: each opens in a new split right of the chat, whatever the right
    /// column holds (#38042), once.
    private var splitsRight: Set<String> = []
    private var opening = false
    private var queue: [(session: String, chat: String, hooks: Hooks)] = []
    /// The pane lookup of the latest open, so an idle tracker can tell its side tabs closed.
    private var pane: ((String) -> String?)?

    public init() {}

    private static var chats: [String: AgentSidePanes] = [:]

    /// The tracker of acpmux chat session `id`, shared by every tab on that chat. Trackers of other
    /// chats whose side tabs all closed are dropped first, so none outlives its side pane.
    public static func chat(_ id: String) -> AgentSidePanes {
        chats = chats.filter { $0.key == id || !$0.value.isSpent }
        if let panes = chats[id] { return panes }
        let panes = AgentSidePanes()
        chats[id] = panes
        return panes
    }

    /// What ``open(_:chat:hooks:)`` asks the app for.
    public struct Hooks {
        /// The pane that holds tab `key`, nil when the tab is closed.
        public var pane: (String) -> String?
        /// Opens `session`, then calls `created` with the new tab and `finished` once it is in
        /// place. The app owns placement and decides it in the serialized right-column turn.
        /// False when nothing opened.
        public var place: (_ session: String, _ created: @escaping @MainActor (String) -> Void,
                           _ finished: @escaping @MainActor () -> Void) -> Bool

        public init(pane: @escaping (String) -> String?,
                    place: @escaping (String, @escaping @MainActor (String) -> Void, @escaping @MainActor () -> Void) -> Bool) {
            self.pane = pane
            self.place = place
        }
    }

    /// Opens side session `session` of chat tab `chat`. The app's right-column owner decides its
    /// placement. False when nothing opened (a waiting open answers true).
    @discardableResult
    public func open(_ session: String, chat: String, hooks: Hooks) -> Bool {
        guard !opening else {
            queue.append((session, chat, hooks))
            return true
        }
        opening = true
        pane = hooks.pane
        tabs.removeAll { hooks.pane($0) == nil }
        let created: @MainActor (String) -> Void = { [weak self] key in self?.record(key) }
        let finished: @MainActor () -> Void = { [weak self] in self?.next() }
        let opened = hooks.place(session, created, finished)
        if !opened { next() }
        return opened
    }

    /// `/side`'s side session `session` opens as a new split right of the chat, not where
    /// ``RightColumnPlacement`` would put it.
    public func splitRight(_ session: String) {
        splitsRight.insert(session)
    }

    /// Whether `session` opens as a split right of the chat (``splitRight(_:)``); its open reads it once.
    public func takeSplitRight(_ session: String) -> Bool {
        splitsRight.remove(session) != nil
    }

    /// Idle, with no side tab still open.
    private var isSpent: Bool {
        guard !opening, queue.isEmpty, let pane else { return false }
        return tabs.allSatisfy { pane($0) == nil }
    }

    private func record(_ key: String) {
        tabs.removeAll { $0 == key }
        tabs.append(key)
    }

    private func next() {
        opening = false
        guard !queue.isEmpty else { return }
        let request = queue.removeFirst()
        open(request.session, chat: request.chat, hooks: request.hooks)
    }
}

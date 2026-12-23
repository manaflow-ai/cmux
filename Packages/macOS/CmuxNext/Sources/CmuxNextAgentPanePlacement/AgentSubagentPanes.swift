import Foundation

/// The agent panes a chat's subagents opened in (`chat.subagentPane`), one tracker per source chat
/// on an acpmux session, so a click in one chat never reuses a tab opened beside another. Each
/// subagent's tab is remembered, so a second request shows the open pane instead of a second one.
/// A new one opens where
/// ``RightColumnPlacement`` puts anything opened on the right of the chat: a split right of it,
/// else one split below what is on the right, else a tab in the right column's lower pane (Leo
/// 2026-10-28: "I mean the right top pane, and then you split to the bottom once so that you get
/// the three items. But you want four items."). Opens run one at a time: a later one reads the
/// column the earlier one's move made, so it waits for that move.
///
/// A subagent pane is a tab on the chat's own acpmux session that shows the subagent's view: it
/// stays a whole chat tab, so closing the chat leaves it working on the same session.
@MainActor
public final class AgentSubagentPanes {
    private var tabs: [String: String] = [:]
    /// The chat tab this tracker opens subagent panes beside (``chat(_:source:)``).
    private var source: String?
    /// Every subagent this chat showed a pane for: an open nobody asked for runs once per subagent, so a page built
    /// again that takes a long-running subagent for new never brings back a pane the person closed (Leo, 2026-11-07:
    /// "it opened up the side sub-agent chat again"). The person's own open shows it again.
    private var shown: Set<String> = []
    private var opening: String?
    /// The subagent whose open runs without focus but that the person asked to see meanwhile (a
    /// click while its pane opens on its own), and when: its pane takes focus once it has opened,
    /// unless the person did something else first (``userActed()``) or ``focusBound`` passed.
    private var focusOnceOpen: (agent: String, at: ContinuousClock.Instant)?
    /// Stops watching for the person's next action while focus is owed.
    private var stopWatching: (() -> Void)?
    /// How long an owed focus waits for its pane: one that lands later takes no focus, as the
    /// person has moved on (an open can take 20 s).
    public static let focusBound: Duration = .seconds(2)
    private var queue: [Request] = []

    /// A waiting request: the subagent, whether it takes focus, the chat tab that asked, and when
    /// focus was asked for (a focus owed like ``focusOnceOpen``). `asked`: the person asked for this pane; it stays
    /// true when the focus lapses (``focusBound``, ``userActed()``), so their open still shows a closed subagent.
    public struct Request: Sendable {
        public var agent: String; public var focus: Bool; public var chat: String; public var at: ContinuousClock.Instant
        public var asked: Bool = false
    }

    public init() {}

    /// Maximum cached per-session trackers before oldest idle trackers evict.
    public static let maxSessions = 512
    private static var touchClock: UInt64 = 0
    private static var sessions: [String: AgentSubagentPanes] = [:]
    private var lastTouch: UInt64 = 0
    private var lastIsOpen: ((String) -> Bool)?

    private func touch() {
        Self.touchClock &+= 1
        lastTouch = Self.touchClock
    }

    /// The tracker identified by `id` (the app scopes this to the acpmux session and source chat).
    public static func session(_ id: String) -> AgentSubagentPanes {
        if let panes = sessions[id] {
            panes.touch()
            return panes
        }
        evictIdleSessionsIfNeeded()
        let panes = AgentSubagentPanes()
        panes.touch()
        sessions[id] = panes
        return panes
    }

    private static func evictIdleSessionsIfNeeded() {
        guard sessions.count >= maxSessions else { return }
        var spent: [(key: String, touch: UInt64)] = []
        var idle: [(key: String, touch: UInt64)] = []
        for (key, panes) in sessions {
            guard panes.opening == nil, panes.queue.isEmpty else { continue }
            if let isOpen = panes.lastIsOpen { panes.prune(isOpen) }
            if panes.tabs.isEmpty {
                spent.append((key, panes.lastTouch))
            } else {
                idle.append((key, panes.lastTouch))
            }
        }
        let target = maxSessions - 1
        for entry in spent.sorted(by: { $0.touch < $1.touch }) {
            guard sessions.count > target else { return }
            sessions[entry.key] = nil
        }
        for entry in idle.sorted(by: { $0.touch < $1.touch }) {
            guard sessions.count > target else { return }
            sessions[entry.key] = nil
        }
    }

    /// The open tab of subagent `agent`; `isOpen` says whether a tab key still exists.
    public func tab(for agent: String, isOpen: (String) -> Bool) -> String? {
        prune(isOpen)
        return tabs[agent]
    }

    /// Starts opening subagent `agent`'s pane for chat tab `chat`; false when another open runs (the
    /// request waits for ``finish()``; a repeat that asks for focus keeps that, from `now`) or this one already runs.
    public func begin(_ agent: String, focus: Bool, asked: Bool? = nil, chat: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard let opening else {
            self.opening = agent
            return true
        }
        if opening == agent, focus { focusOnceOpen = (agent, now) }
        if let index = queue.firstIndex(where: { $0.agent == agent }) {
            if focus { (queue[index].focus, queue[index].at) = (true, now) }
            if asked ?? focus { queue[index].asked = true }
        } else if opening != agent { queue.append(Request(agent: agent, focus: focus, chat: chat, at: now, asked: asked ?? focus)) }
        return false
    }

    /// Ends the open that runs; returns the next waiting request, if any, without focus once its
    /// ``focusBound`` has passed at `now`.
    public func finish(now: ContinuousClock.Instant = .now) -> Request? {
        opening = nil
        focusOnceOpen = nil
        guard !queue.isEmpty else { return settled(nil) }
        var next = queue.removeFirst()
        if next.focus, now - next.at > Self.focusBound { next.focus = false }
        return settled(next)
    }

    /// Whether subagent `agent`'s running open still owes the person focus at `now`
    /// (``begin(_:focus:chat:now:)``).
    func owesFocus(_ agent: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard let focusOnceOpen, focusOnceOpen.agent == agent else { return false }
        return now - focusOnceOpen.at <= Self.focusBound
    }

    /// The person clicked, pressed a key or moved focus after asking: their latest action wins, so
    /// no owed focus lands.
    public func userActed() {
        focusOnceOpen = nil
        for index in queue.indices { queue[index].focus = false }
        _ = settled(nil)
    }

    /// Stops watching for the person's next action once no focus is owed; returns `request`.
    private func settled(_ request: Request?) -> Request? {
        if focusOnceOpen == nil, !queue.contains(where: { $0.focus }) {
            stopWatching?()
            stopWatching = nil
        }
        return request
    }

    /// What ``open(_:focus:chat:hooks:)`` asks the app for.
    public struct Hooks {
        /// Whether a tab key still exists.
        public var isOpen: (String) -> Bool
        /// Focuses tab `key`; `script` for a focus the user did not ask for (a refocus).
        public var focus: (_ key: String, _ script: Bool) -> Void
        /// Re-reveals `turn` (`subagent:<id>`) in an already-open tab `key` when the subagent is clicked again.
        public var reveal: (_ key: String, _ turn: String) -> Void
        /// Opens the subagent's tab where `decision` says, beside chat tab `chat` (its panes are
        /// ``RightColumnPlacement/Column`` keys); calls `created` with the new tab, then `finished`
        /// with whether it moved. False when nothing opened.
        public var place: (_ chat: String, _ decision: RightColumnPlacement.Decision<String>, _ created: @escaping @MainActor (String) -> Void,
                           _ finished: @escaping @MainActor (Bool) -> Void) -> Bool
        /// The right column beside chat tab `key` as the window shows it now.
        public var column: (String) -> RightColumnPlacement.Column
        /// Runs a waiting request.
        public var again: (Request) -> Void
        /// The time, for ``focusBound``.
        public var now: () -> ContinuousClock.Instant
        /// Calls `acted` on the person's next action (the app's: CmuxNextAgentPane's
        /// `AgentSubagentPanes.watchUser`); returns what stops watching.
        public var watchUser: (_ acted: @escaping @MainActor @Sendable () -> Void) -> () -> Void

        public init(isOpen: @escaping (String) -> Bool, focus: @escaping (String, Bool) -> Void,
                    reveal: @escaping (_ key: String, _ turn: String) -> Void = { _, _ in },
                    place: @escaping (String, RightColumnPlacement.Decision<String>, @escaping @MainActor (String) -> Void, @escaping @MainActor (Bool) -> Void) -> Bool,
                    column: @escaping (String) -> RightColumnPlacement.Column = { _ in RightColumnPlacement.Column() },
                    again: @escaping (Request) -> Void, now: @escaping () -> ContinuousClock.Instant = { .now },
                    watchUser: @escaping (@escaping @MainActor @Sendable () -> Void) -> () -> Void) {
            self.isOpen = isOpen
            self.focus = focus
            self.reveal = reveal
            self.place = place
            self.column = column
            self.again = again
            self.now = now
            self.watchUser = watchUser
        }
    }

    /// Shows subagent `agent`'s pane for chat tab `chat`: focuses the open one (with `focus`), or
    /// opens one where ``RightColumnPlacement`` says; one open at a time. An
    /// unfocused open moves the tab with the daemon's `keep_focus` (cx-3hw0i), so the chat keeps
    /// focus throughout. `asked` (default: `focus`): the person asked for it; an open nobody asked for skips a
    /// subagent this chat already showed, and hands its turn to the next waiting request. False when nothing opened.
    public func open(_ agent: String, focus: Bool, asked: Bool? = nil, chat: String, hooks: Hooks) -> Bool {
        lastIsOpen = hooks.isOpen
        touch()
        if let open = tab(for: agent, isOpen: hooks.isOpen) {
            // Every open shows the subagent in its tab, not only that tab: its page may show the chat by now (Escape,
            // a page built again), and a focus alone left the click looking like it did nothing (Leo, 2026-12-08: "me
            // clicking the subagent does not show it"). Only the person's open (`focus`) also moves focus there.
            hooks.reveal(open, Self.reveal(agent))
            if focus { hooks.focus(open, false) }
            return true
        }
        let asked = asked ?? focus
        if !asked, shown.contains(agent) {
            if opening == nil, let request = finish(now: hooks.now()) { hooks.again(request) }
            return false
        }
        guard begin(agent, focus: focus, asked: asked, chat: chat, now: hooks.now()) else {
            if focus, stopWatching == nil {
                stopWatching = hooks.watchUser { [weak self] in self?.userActed() }
            }
            return true
        }
        let next: @MainActor (Bool) -> Void = { [weak self] _ in
            guard let self else { return }
            // A click that came while this pane opened without focus, with nothing done since and
            // not too long ago: the pane takes it now.
            if !focus, self.owesFocus(agent, now: hooks.now()), let key = self.tab(for: agent, isOpen: hooks.isOpen) { hooks.focus(key, false) }
            if let request = self.finish(now: hooks.now()) { hooks.again(request) }
        }
        let decision = RightColumnPlacement.decide(hooks.column(chat))
        let created: @MainActor (String) -> Void = { [weak self] key in self?.record(agent, tab: key) }
        let opened = hooks.place(chat, decision, created, next)
        if !opened { next(false) }
        return opened
    }

    /// Records the tab that shows subagent `agent`.
    public func record(_ agent: String, tab key: String) {
        tabs[agent] = key
        shown.insert(agent)
    }

    private func prune(_ isOpen: (String) -> Bool) {
        tabs = tabs.filter { isOpen($0.value) }
    }

    /// The `revealTurn` value that opens a pane on subagent `agent`'s view (the page's
    /// `SUBAGENT_REVEAL`).
    public static func reveal(_ agent: String) -> String { "subagent:\(agent)" }
}

// One tracker per source chat, and where its remembered tabs still count as beside it (#29676).
extension AgentSubagentPanes {
    /// The tracker of source chat `source` on acpmux session `session`: a session can have several chat
    /// tabs, and each keeps its own remembered subagent tabs, so a click in one chat never reuses a tab
    /// opened beside another (and never pulls the person into another workspace).
    public static func chat(_ session: String, source: String) -> AgentSubagentPanes {
        let panes = self.session("\(session):\(source)")
        panes.source = source
        return panes
    }

    /// Subagent tab `own` goes back to the chat tab that opened it (Lucas, 2026-11-06: "close the subagent
    /// tab, and bring them back to the open chat instead"): `focus` that tab, then `close` this one; the
    /// chat stays open in its own tab, so the close never needs to ask. False when no tracker remembers
    /// an opener, or its tab is gone (`exists`).
    public static func back(from own: String, resolve: (String) -> String, exists: (String) -> Bool,
                            focus: (String) -> Void, close: (String) -> Void) -> Bool {
        // The opener's key as it is now: a chat tab that was provisional when it opened the split has its own key since.
        guard let source = opener(ofTab: own, resolve: resolve).map(resolve), source != own, exists(source) else { return false }
        focus(source)
        close(own)
        return true
    }

    /// The chat tab that opened subagent tab `key` (``chat(_:source:)``'s `source`), or nil when no
    /// tracker remembers it. `resolve` maps a provisional tab key to the tab's key now.
    public static func opener(ofTab key: String, resolve: (String) -> String) -> String? {
        for panes in sessions.values {
            guard let source = panes.source, panes.tabs.values.contains(where: { resolve($0) == key }) else { continue }
            return source
        }
        return nil
    }

    /// Whether a remembered subagent tab at `candidate` is still in the clicked chat's pane (`source`) or
    /// in one of the panes of its current right column (`column`). Pane keys are scoped to a daemon (a
    /// workspace's store), so both the pane and its owner must match. Nil: not located.
    public static func isBeside<Pane: Equatable>(source: (pane: Pane, owner: ObjectIdentifier)?, candidate: (pane: Pane, owner: ObjectIdentifier)?,
                                                 column: () -> [(pane: Pane, owner: ObjectIdentifier)?]) -> Bool {
        guard let source, let candidate, source.owner == candidate.owner else { return false }
        if source.pane == candidate.pane { return true }
        return column().contains { $0.map { $0.owner == candidate.owner && $0.pane == candidate.pane } ?? false }
    }
}

import CmuxNextCompat
public import CmuxNextDaemon
import Foundation

/// The acpmux sessions open tabs show, by session: the Priority view lists a chat that asks to be opened first
/// (`sidebarRequiresOpen`) only while a tab shows it (`SidebarPriorityFeed.Hooks.isOpened`). It used to walk every
/// workspace, screen, pane and tab of every machine on each panel pass, so any tab change, lane step or mark re-read
/// the whole session per window. Here each live tab's session is one observation (`ObservedItems`), joined into a
/// count per session: one tab's change touches that tab and its session's cell, and a reader of a session's cell
/// wakes only when that session opens or closes. A change of the tab list (a tab made or closed) recounts, as
/// `SidebarChatHistoryFeed` does. Started at the first ask (the Priority view is off by default), then kept. The
/// app's one is `AgentPriorityChats.openedSessions`.
@MainActor
public final class AgentOpenedSessions {
    /// One live tab's session (nil: no agent chat, or none bound yet).
    nonisolated struct Opened: Equatable, Sendable {
        var session: String?
    }

    /// Every live tab of every machine (reads only the tab lists), and the session one tab shows.
    private var tabs: (@MainActor @Sendable () -> [TabModel])?
    private var session: (@MainActor @Sendable (TabModel) -> String?)?
    private let opened = ObservedMap<String, Bool>()
    /// By session: how many live tabs show it.
    private var holders: [String: Int] = [:]
    private var observed: ObservedItems<TabModel, Opened>?
    private var listTask: Task<Void, Never>?

    public init() {}

    /// Where the tabs come from: `tabs` lists every live tab (it must read only the stores' tab lists) and `session`
    /// names the session one tab shows. Set again, it starts over at the next ask.
    public func follow(tabs: @escaping @MainActor @Sendable () -> [TabModel], session: @escaping @MainActor @Sendable (TabModel) -> String?) {
        stop()
        holders = [:]
        opened.compact { _ in false }
        self.tabs = tabs
        self.session = session
    }

    /// Whether a live tab shows `session`; observes that session's cell only.
    public func contains(_ session: String) -> Bool {
        start()
        return opened[session] ?? false
    }

    /// Stops following the tabs until the next ask.
    func stop() {
        listTask?.cancel()
        listTask = nil
        observed?.cancelAll()
        observed = nil
    }

    private func start() {
        guard listTask == nil, let session, let tabs else { return }
        observed = ObservedItems(item: { tab in Opened(session: session(tab)) },
                                 same: { $0 == $1 }, changedItem: { [weak self] change in self?.itemChanged(change) })
        // The tab list only (each store's `liveTabs` reads its tab-list revision), never a tab's fields: those are
        // each tab's own observation. The first list comes a hop after the first ask (never read inside the asking
        // panel's observation, which would then wake on every tab list change); each session's cell then wakes that
        // panel when it opens.
        // task-owner: this object (cancelled by `stop` and `follow`); event-driven (Observation)
        listTask = Task { [weak self] in
            for await list in ObservationStream({ ObservationTrigger(tabs()) }) {
                self?.listChanged(list.value)
            }
        }
    }

    /// The live tab list changed: recount (tabs already observed are not mapped again), and write the cells of
    /// sessions that opened or closed.
    private func listChanged(_ tabs: [TabModel]) {
        guard let observed else { return }
        var next: [String: Int] = [:]
        for session in observed.items(for: tabs, id: { "\(ObjectIdentifier($0))" }).compactMap(\.session) {
            next[session, default: 0] += 1
        }
        for session in holders.keys where next[session] == nil { opened.removeValue(forKey: session) }
        for session in next.keys where holders[session] == nil { opened[session] = true }
        holders = next
    }

    /// One live tab's session changed: only the sessions it showed before and now are touched.
    private func itemChanged(_ change: ObservedItems<TabModel, Opened>.Change) {
        ObservationWork.visited([change.old.session, change.new.session].compactMap(\.self).count, "AgentOpenedSessions.join")
        if let session = change.old.session, let count = holders[session] {
            holders[session] = count > 1 ? count - 1 : nil
            if count == 1 { opened.removeValue(forKey: session) }
        }
        if let session = change.new.session {
            let count = holders[session] ?? 0
            holders[session] = count + 1
            if count == 0 { opened[session] = true }
        }
    }
}

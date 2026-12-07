public import CmuxNextAgentActivity
import CmuxNextCompat
import CmuxNextDesign
public import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Observation

/// The sidebar's Priority view (`sidebar.priorityView.enabled`, an App Store item, off by default):
/// personal and explicitly opened/pinned acpmux chats, and every agent chat on the other
/// machines the app shows, ranked by what needs the person (`AgentPriorityRanking`), at the top of each window's sidebar while the titlebar bell is on
/// (`sidebar.priorityView.shown`). Event-driven: it redraws when a lane, a mark or the setting
/// changes, and at the next snooze end, never on a poll. The App passes the settings, the
/// shortcut, the chat jump and the row actions' runner (its own target keeps them out of
/// CmuxNextApp, code-quality SW14); the chats and their marks are `AgentPriorityChats`.
@MainActor
public final class SidebarPriorityFeed {
    /// `sidebar.priorityView.enabled` and `.shown`, read inside an observation scope.
    public struct Settings {
        public var enabled: @MainActor () -> Bool
        public var shown: @MainActor () -> Bool
        /// `sidebar.priorityView.filters`: the All, Waiting, Unread and Running chips with their counts,
        /// and Mark All as Read.
        public var filters: @MainActor () -> Bool
        /// `sidebar.priorityView.showIdle`: off, only chats that need the person or run a turn are
        /// listed (a pinned or dragged idle chat stays).
        public var showIdle: @MainActor () -> Bool
        /// `sidebar.priorityView.statusWords`: each row says its state in words.
        public var statusWords: @MainActor () -> Bool
        public init(enabled: @escaping @MainActor () -> Bool, shown: @escaping @MainActor () -> Bool,
                    filters: @escaping @MainActor () -> Bool = { false }, showIdle: @escaping @MainActor () -> Bool = { true },
                    statusWords: @escaping @MainActor () -> Bool = { false }) {
            self.enabled = enabled
            self.shown = shown
            self.filters = filters
            self.showIdle = showIdle
            self.statusWords = statusWords
        }

        /// The app's: each key read from the live settings (`DesignSettings.shared.sidebarSections`), so a
        /// settings or theme-file save redraws the view.
        @MainActor public static var app: Settings {
            let preferences = { DesignSettings.shared.sidebarSections }
            return Settings(enabled: { preferences().priorityViewEnabled }, shown: { preferences().priorityViewShown },
                            filters: { preferences().priorityViewFilters }, showIdle: { preferences().priorityViewShowIdle },
                            statusWords: { preferences().priorityViewStatusWords })
        }
    }

    /// What the feed asks of the App.
    public struct Hooks {
        /// The Toggle Priority View shortcut for the bell's tooltip.
        public var shortcut: @MainActor () -> String?
        /// Opens the chat.
        public var open: @MainActor (AgentActivityLane) -> Void
        /// Runs the registered action of a row's button (mark read, pin, snooze, archive), the
        /// one its right-click menu and the palette run too.
        public var rowAction: @MainActor (SidebarPriorityAction) -> Void
        /// Runs Toggle Priority View (the bell).
        public var toggleShown: @MainActor () -> Void
        /// Whether an open tab shows a session id, read inside the panel observation: one session's answer, so the
        /// panel never walks every tab (the App keeps a count per session, `AgentOpenedSessions`).
        public var isOpened: @MainActor (String) -> Bool
        /// Opens a chat by its session id, for an archived chat no lane lists (a closed one).
        public var openSession: @MainActor (String) -> Void

        public init(shortcut: @escaping @MainActor () -> String?, open: @escaping @MainActor (AgentActivityLane) -> Void,
                    rowAction: @escaping @MainActor (SidebarPriorityAction) -> Void, toggleShown: @escaping @MainActor () -> Void,
                    isOpened: @escaping @MainActor (String) -> Bool = { _ in false },
                    openSession: @escaping @MainActor (String) -> Void = { _ in }) {
            self.shortcut = shortcut
            self.open = open
            self.rowAction = rowAction
            self.toggleShown = toggleShown
            self.isOpened = isOpened
            self.openSession = openSession
        }
    }

    private let settings: Settings
    private let hooks: Hooks
    private let chats: AgentPriorityChats
    private var marks: AgentPriorityMarks { chats.marks }
    private let ranking = AgentPriorityRanking()
    /// Bumped when a snooze ends or an idle chat ages out, so the rows redraw with no other change.
    private let clock = PriorityClock()
    /// How many archived rows the open Archived fold shows (Show More adds a page).
    private let archivedPage = ArchivedPage()
    /// How many done rows the open Done fold shows (Show More adds a page).
    private let donePage = ArchivedPage()
    private let nextChange = DemandTimer(owner: "sidebar-priority-next-change")

    public init(settings: Settings, hooks: Hooks, chats: AgentPriorityChats) {
        self.settings = settings
        self.hooks = hooks
        self.chats = chats
    }

    /// The window's Allow and Deny on its answerable rows and Needs You items (``SidebarApprovals``);
    /// nil: no row answers.
    var approvals: SidebarApprovals?

    /// Feeds `view` until the task is cancelled (the window's sidebar bridge owns it), with
    /// `approvals` answering its rows and its Needs You tray.
    public func start(_ view: SidebarView, approvals: SidebarApprovals? = nil) -> Task<Void, Never> {
        self.approvals = approvals
        let feed = observe(view)
        guard let approvals else { return feed }
        return feed.cancelling(approvals.followLanes())
            .cancelling(approvals.followTray(view) { SidebarSessionTreeFeed.shared.workspaces(showing: $0) })
    }

    private func observe(_ view: SidebarView) -> Task<Void, Never> {
        view.onPriorityAction = { [weak self] action in self?.perform(action) }
        // task-owner: the sidebar bridge (cancelled in teardown); event-driven (Observation)
        // The task holds the feed: it lives as long as the window's sidebar shows it.
        return Task { [self, weak view] in
            for await panel in ObservationStream({ self.panel() }) {
                view?.showPriority(panel)
                // The chats the rows were built from (`panel`), else (the view not installed) built now.
                let built = self.built ?? chats.snapshot()
                self.built = nil
                scheduleNextChange(built)
                // A store is empty while its watch is down or not up yet (a machine's tree while it
                // is not connected): pruning then would drop the marks of every chat it reports, so
                // prune only while every one is live.
                if chats.complete(built) { marks.prune(keeping: Set(built.lanes.map(\.id))) }
            }
        }
    }

    /// The chats the last `panel` built, for that change's next wake and prune.
    private var built: AgentPriorityChats.Snapshot?

    /// What the sidebar shows now; nil while the view is not installed. Read inside an observation
    /// scope. With the bell off only the rows that need the person are kept (for the bell's dot), so
    /// a working chat's progress redraws nothing.
    func panel() -> SidebarPriorityPanel? {
        guard settings.enabled() else { return nil }
        let shown = settings.shown(), state = marks.state
        _ = clock.ticks
        let built = chats.snapshot()
        self.built = built
        let visible = Set(built.lanes.filter {
            !$0.sidebarRequiresOpen || state.pinned.contains($0.id) || hooks.isOpened($0.id)
        }.map(\.id))
        let answerable = approvals?.answerable ?? [:]
        let showIdle = settings.showIdle()
        let now = Date()
        let entries = chats.entries(built, now: now).filter { entry in
            guard visible.contains(entry.id) else { return false }
            // Without idle rows the view is the Codex app's activity list: waiting, unread, running
            // (and failed or Red CI). A chat the person pinned or dragged to a place stays.
            return showIdle || entry.state != .idle || entry.pinned || state.placed[entry.id] != nil
        }.map { entry in
            var entry = entry
            entry.answerRequest = entry.state == .needsYou ? answerable[entry.id] : nil
            return entry
        }
        listed = entries
        let filters = settings.filters() ? SidebarPriorityFilterBar(selected: state.filter, all: entries) : nil
        let rows = shown ? entries.filter { filters?.selected.includes($0) ?? true } : entries.filter(\.needsAttention)
        return SidebarPriorityPanel(entries: rows, shown: shown, collapsed: state.collapsed, shortcut: hooks.shortcut(),
                                    filters: filters, statusWords: settings.statusWords(),
                                    snoozed: shown ? snoozed(built, open: state.snoozedOpen, now: now) : SidebarSnoozedChats(),
                                    done: shown ? done(open: state.doneOpen) : SidebarArchivedChats(),
                                    archived: shown ? archived(open: state.archivedOpen) : SidebarArchivedChats())
    }

    /// Every row the last `panel` listed, in rank order, before a filter picked some: Mark All as
    /// Read marks them, and a drag under a filter keeps the others' places.
    private var listed: [SidebarPriorityEntry] = []

    /// The whole list's order after the person dragged a row to `order` under a filter, which shows
    /// only some rows: the shown rows take the slots they held in the whole list, in their new order,
    /// and every hidden row keeps its slot.
    static func merged(_ order: [String], into all: [String]) -> [String] {
        let shown = Set(order)
        guard order.count < all.count, shown.isSubset(of: all) else { return order }
        var next = order.makeIterator()
        return all.map { shown.contains($0) ? next.next() ?? $0 : $0 }
    }

    /// The Snoozed fold: snoozed chats, folded by default.
    private func snoozed(_ snapshot: AgentPriorityChats.Snapshot, open: Bool, now: Date) -> SidebarSnoozedChats {
        let rows = chats.snoozedEntries(snapshot: snapshot, now: now)
        guard !rows.isEmpty else { return SidebarSnoozedChats() }
        return SidebarSnoozedChats(count: rows.count, rows: open ? rows : [], folded: !open)
    }

    /// The Done fold: settled chats (`settledReason != nil`), folded by default.
    private func done(open: Bool) -> SidebarArchivedChats {
        let count = chats.archivedChats.settledCount
        guard open, count > 0 else { return SidebarArchivedChats(count: count) }
        return SidebarArchivedChats(count: count, rows: chats.doneEntries(limit: donePage.limit), folded: false)
    }

    /// The Archived fold: plain archived chats (`settledReason == nil`), folded by default.
    private func archived(open: Bool) -> SidebarArchivedChats {
        let count = chats.archivedChats.plainArchivedCount
        guard open, count > 0 else { return SidebarArchivedChats(count: count) }
        return SidebarArchivedChats(count: count, rows: chats.plainArchivedEntries(limit: archivedPage.limit), folded: false)
    }

    /// A row's buttons run their registered actions (`Hooks.rowAction`); the fold, the bell and a
    /// dragged row's place are the view's own.
    func perform(_ action: SidebarPriorityAction) {
        switch action {
        case .open(let id): if let lane = chats.lane(id) { hooks.open(lane) }
        case .markRead, .togglePin, .snooze, .archive, .restore,
             .snoozeChoice, .snoozeCustom, .wake, .settle, .reopen, .toggleNeverSettle:
            hooks.rowAction(action)
        case .answer(let id, let request, let allow): approvals?.answer(session: id, request: request, allow: allow)
        case .setCollapsed(let collapsed): marks.setCollapsed(collapsed)
        case .place(let id, let order):
            // Under a filter the shown rows trade the slots they held in the whole list, so each
            // keeps its new slot; under All only the dragged row moved.
            let all = listed.map(\.id)
            marks.place(id, in: Self.merged(order, into: all), moved: order.count < all.count ? Set(order) : [])
        case .toggleShown: hooks.toggleShown()
        case .setFilter(let filter): marks.setFilter(filter)
        case .markAllRead:
            for entry in listed where entry.canMarkRead { hooks.rowAction(.markRead(entry.id)) }
        case .openArchived(let id), .openDone(let id), .openSnoozed(let id):
            if let lane = chats.lane(id) { hooks.open(lane) } else { hooks.openSession(id) }
        case .setArchivedFolded(let folded):
            if folded { archivedPage.limit = SidebarArchivedChats.pageSize }
            marks.setArchivedOpen(!folded)
        case .showMoreArchived: archivedPage.limit += SidebarArchivedChats.pageSize
        case .setSnoozedFolded(let folded):
            marks.setSnoozedOpen(!folded)
        case .setDoneFolded(let folded):
            if folded { donePage.limit = SidebarArchivedChats.pageSize }
            marks.setDoneOpen(!folded)
        case .showMoreDone: donePage.limit += SidebarArchivedChats.pageSize
        }
    }

    /// Wakes at the next change no lane or mark makes (a snooze end, an idle chat aging out), and
    /// again after it: a wake that leaves the rows as they were (the bell off) emits nothing.
    private func scheduleNextChange(_ built: AgentPriorityChats.Snapshot) {
        let now = Date()
        guard let next = ranking.nextChange(built.lanes, marks: marks.state, now: now, failingChecks: built.failingChecks) else {
            return nextChange.cancel()
        }
        // Rounded up and a little late, so the wake never lands just before the change.
        let milliseconds = Int64((max(1, next.timeIntervalSince(now)) * 1000).rounded(.up)) + 50
        nextChange.schedule(after: .milliseconds(milliseconds)) { @MainActor [weak self] in
            guard let self else { return }
            clock.ticks += 1
            scheduleNextChange(chats.snapshot())
        }
    }
}

/// The open Archived fold's page; observed, so Show More redraws.
@Observable @MainActor
final class ArchivedPage {
    var limit = SidebarArchivedChats.pageSize
}

/// Bumped at each time-only change of the Priority rows; observed, so a bump redraws.
@Observable @MainActor
final class PriorityClock {
    var ticks = 0
}

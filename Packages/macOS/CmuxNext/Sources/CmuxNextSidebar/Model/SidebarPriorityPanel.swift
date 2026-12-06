public import Foundation
public import CmuxNextDesign

/// One chat in the sidebar's Priority view: every agent chat on every machine, the ones that need
/// the person first. The App ranks them (`AgentPriorityRanking`); the sidebar only draws them in
/// the order it gets and sends the person's choices back (`SidebarPriorityAction`).
public nonisolated struct SidebarPriorityEntry: Hashable, Sendable, Identifiable {
    /// What the chip at the row's right says.
    public enum State: Hashable, Sendable {
        /// A permission prompt or a question waits for the person.
        case needsYou
        /// The last turn answered and nobody has seen it yet.
        case done
        /// The last turn failed.
        case failed
        /// The agent process or its machine is gone.
        case lost
        /// Red CI: a pull request of the chat's (its folder's branch's, or one it opened) has
        /// failing checks.
        case ciFailing
        /// A turn runs, since the date when known.
        case working(since: Date?)
        case idle
    }

    /// The chat's session id.
    public let id: String
    public var title: String
    /// The project (the session folder's name), else nil.
    public var project: String?
    /// The session's agent brand mark (`AgentBrandID`, `SidebarItemInfo.agentBrand(forHarness:)`), nil when
    /// its harness has none.
    public var brand: String?
    /// Stable fallback color when the harness has no registered mark.
    public var agentColor: GroupColor?
    /// The machine it runs on, nil on this Mac; its tag takes the machine's color.
    public var machine: String?
    /// The latest line from the chat, up to two lines in the row.
    public var preview: String?
    public var state: State
    /// The blue dot: the person has not seen the chat's latest result.
    public var unread: Bool
    /// Pinned to the Priority view: first in its tier, and kept while idle.
    public var pinned: Bool
    /// True when the chat recently woke from snooze and still carries its unread mark.
    public var wokeFromSnooze: Bool
    /// Per-chat opt-out from auto-settle (`autoSettle=never`).
    public var neverSettle: Bool
    /// The id of the chat's one pending tool permission when the row can answer it (Allow, Deny, y
    /// and n): the App read it from this Mac's acpmux. Nil for a question, several prompts or another
    /// machine's chat; those open the chat. An answer names it, so it never answers a later request.
    public var answerRequest: String?
    /// The row shows Allow and Deny.
    public var answerable: Bool { answerRequest != nil }

    public init(id: String, title: String, project: String? = nil, machine: String? = nil, preview: String? = nil,
                state: State, unread: Bool = false, pinned: Bool = false, wokeFromSnooze: Bool = false,
                neverSettle: Bool = false, brand: String? = nil,
                agentColor: GroupColor? = nil, answerRequest: String? = nil) {
        self.id = id
        self.title = title
        self.project = project
        self.brand = brand
        self.agentColor = agentColor
        self.machine = machine
        self.preview = preview
        self.state = state
        self.unread = unread
        self.pinned = pinned
        self.wokeFromSnooze = wokeFromSnooze
        self.neverSettle = neverSettle
        self.answerRequest = answerRequest
    }

    /// Needs the person: waiting on them, finished unseen, failed, lost or Red CI.
    public var needsAttention: Bool {
        switch state {
        case .needsYou, .done, .failed, .lost, .ciFailing: true
        case .working, .idle: false
        }
    }

    /// Mark as Read applies: a result or a failure. A question is answered, not read, and red
    /// checks stay until they pass, so a Red CI row has nothing to mark read.
    public var canMarkRead: Bool { needsAttention && state != .needsYou && state != .ciFailing }
}

/// What the sidebar's Priority view shows while it is installed (`sidebar.priorityView.enabled`):
/// the titlebar bell, and while the bell is on, the rows in rank order.
public nonisolated struct SidebarPriorityPanel: Hashable, Sendable {
    public var entries: [SidebarPriorityEntry]
    /// The bell is on: the view shows at the top of the sidebar. Off, only the bell shows.
    public var shown: Bool
    /// Folded to its header, which then shows the attention count.
    public var collapsed: Bool
    /// The toggle action's shortcut as the person sees it ("⌥⌘K"), for the bell's tooltip.
    public var shortcut: String?
    /// The filter chips under the header (`sidebar.priorityView.filters`), nil while they are off;
    /// `entries` are then every row, else only the picked filter's.
    public var filters: SidebarPriorityFilterBar?
    /// Each row says its state in words beside its status mark (`sidebar.priorityView.statusWords`).
    public var statusWords: Bool

    /// The Snoozed fold under active rows: snoozed chats, folded by default.
    public var snoozed: SidebarSnoozedChats
    /// The Done fold under Snoozed: settled chats (manual or auto-settled on PR merge/close/idle), folded by default.
    public var done: SidebarArchivedChats
    /// The Archived fold at the bottom of the rows: plain archived chats, folded by default.
    public var archived: SidebarArchivedChats

    public init(entries: [SidebarPriorityEntry], shown: Bool = true, collapsed: Bool = false, shortcut: String? = nil,
                filters: SidebarPriorityFilterBar? = nil, statusWords: Bool = false,
                snoozed: SidebarSnoozedChats = SidebarSnoozedChats(),
                done: SidebarArchivedChats = SidebarArchivedChats(),
                archived: SidebarArchivedChats = SidebarArchivedChats()) {
        self.entries = entries
        self.shown = shown
        self.collapsed = collapsed
        self.shortcut = shortcut
        self.filters = filters
        self.statusWords = statusWords
        self.snoozed = snoozed
        self.done = done
        self.archived = archived
    }

    /// The rows that need the person (the folded header's count and the bell's dot), the ones a
    /// filter hides included.
    public var attentionCount: Int { filters?.attention ?? entries.count(where: \.needsAttention) }
    /// The bell carries a dot while something needs the person and the rows are out of sight.
    public var bellDot: Bool { attentionCount > 0 && (!shown || collapsed) }
}

/// One archived or settled chat in the Done / Archived fold: its title, folder, timestamp, and optional settle reason.
public nonisolated struct SidebarArchivedChat: Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var project: String?
    public var archivedAt: Date?
    /// Why it was settled (`"merged"`, `"closed"`, `"idle"`, `"manual"`); nil for a plain Archive.
    public var settledReason: String?

    public init(id: String, title: String, project: String? = nil, archivedAt: Date? = nil, settledReason: String? = nil) {
        self.id = id
        self.title = title
        self.project = project
        self.archivedAt = archivedAt
        self.settledReason = settledReason
    }
}

/// The Priority view's Archived fold (as the Claude app keeps archived sessions, and as the sidebar's
/// workspace Archived fold looks): a header "Archived (N)" while any chat is archived, folded by default;
/// unfolded, the newest archives first, one page at a time. Folded it holds no rows, so it costs one
/// count however many chats are archived.
public nonisolated struct SidebarArchivedChats: Hashable, Sendable {
    /// How many chats are archived (the header's count).
    public var count: Int
    /// The rows shown: empty while folded.
    public var rows: [SidebarArchivedChat]
    public var folded: Bool

    /// The rows one page adds (Show More).
    public static let pageSize = 20

    public init(count: Int = 0, rows: [SidebarArchivedChat] = [], folded: Bool = true) {
        self.count = count
        self.rows = folded ? [] : rows
        self.folded = folded
    }

    /// The fold shows: some chat is archived.
    public var isVisible: Bool { count > 0 }
    /// More archived chats wait past the shown rows (the Show More row).
    public var hiddenCount: Int { folded ? 0 : max(0, count - rows.count) }
}

/// A choice the person made in the Priority view. The App carries it out.
public nonisolated enum SidebarPriorityAction: Hashable, Sendable {
    /// Open or focus the chat.
    case open(String)
    case markRead(String)
    case togglePin(String)
    /// Hide the row until its state changes or an hour passes.
    case snooze(String)
    case archive(String)
    /// Allow (once) or Deny the chat's pending tool permission `request` (its id), from an answerable
    /// row's buttons or its y and n keys. A request that ended meanwhile is answered nothing.
    case answer(String, request: String, allow: Bool)
    case setCollapsed(Bool)
    /// The person dragged the chat; the view now shows `order` (top first). It keeps that place.
    case place(String, order: [String])
    /// The titlebar bell: show or hide the view.
    case toggleShown
    /// A filter chip: show only that filter's rows (`sidebar.priorityView.filters`).
    case setFilter(SidebarPriorityFilter)
    /// Mark every unseen result and failure read, the rows a filter hides included.
    case markAllRead
    /// Open an archived chat from the Archived fold (it opens as any chat does; it stays archived).
    case openArchived(String)
    /// Restore an archived chat: it leaves the fold and lists again.
    case restore(String)
    /// Fold or unfold the Archived fold.
    case setArchivedFolded(Bool)
    /// The Archived fold's Show More: one more page of rows.
    case showMoreArchived
    /// Snooze with a preset or custom date.
    case snoozeChoice(String, SnoozeChoice)
    /// Open the Custom Snooze sheet for a chat.
    case snoozeCustom(String)
    /// Wake a snoozed chat immediately.
    case wake(String)
    /// Settle (mark done) a chat.
    case settle(String)
    /// Reopen a settled chat.
    case reopen(String)
    /// Toggle per-chat Never Auto-Settle.
    case toggleNeverSettle(String)
    /// Open a snoozed chat from the Snoozed fold.
    case openSnoozed(String)
    /// Fold or unfold the Snoozed fold.
    case setSnoozedFolded(Bool)
    /// Open a settled chat from the Done fold.
    case openDone(String)
    /// Fold or unfold the Done fold.
    case setDoneFolded(Bool)
    /// The Done fold's Show More: one more page of rows.
    case showMoreDone
}

/// The Priority view's filters (`sidebar.priorityView.filters`): every row, or only the chats
/// waiting on the person, the ones with a result they have not seen, or the ones running a turn.
/// The tiers are the ranking's (`AgentPriorityRanking`, from acpmux's lane state); a filter only
/// picks some of them.
public nonisolated enum SidebarPriorityFilter: String, CaseIterable, Codable, Hashable, Sendable {
    case all, waiting, unread, running

    /// Whether `entry` shows under this filter. Unread is a finished result or a failure the person
    /// has not seen; Red CI and idle rows show only under All.
    public func includes(_ entry: SidebarPriorityEntry) -> Bool {
        switch (self, entry.state) {
        case (.all, _), (.waiting, .needsYou), (.unread, .done), (.unread, .failed), (.unread, .lost), (.running, .working): true
        default: false
        }
    }
}

/// The filter chips' state: which one is picked and how many rows each would show.
public nonisolated struct SidebarPriorityFilterBar: Hashable, Sendable {
    public var selected: SidebarPriorityFilter
    /// Rows under each filter, over every row (not only the picked filter's).
    public var counts: [SidebarPriorityFilter: Int]
    /// Every row that needs the person, for the folded header and the bell.
    public var attention: Int
    /// Rows Mark All as Read would mark (`SidebarPriorityEntry.canMarkRead`).
    public var markable: Int

    public init(selected: SidebarPriorityFilter, counts: [SidebarPriorityFilter: Int] = [:], attention: Int = 0, markable: Int = 0) {
        self.selected = selected
        self.counts = counts
        self.attention = attention
        self.markable = markable
    }

    /// The bar over `all` (every row) with `selected` picked.
    public init(selected: SidebarPriorityFilter, all: [SidebarPriorityEntry]) {
        var counts: [SidebarPriorityFilter: Int] = [:]
        for filter in SidebarPriorityFilter.allCases { counts[filter] = all.count(where: filter.includes) }
        self.init(selected: selected, counts: counts, attention: all.count(where: \.needsAttention),
                  markable: all.count(where: \.canMarkRead))
    }

    public func count(_ filter: SidebarPriorityFilter) -> Int { counts[filter] ?? 0 }
}

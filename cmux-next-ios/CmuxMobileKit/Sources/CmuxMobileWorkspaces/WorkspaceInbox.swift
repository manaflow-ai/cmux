import CmuxMobileModel
import Foundation

/// What a workspace row says about its workspace, highest priority first
/// (SPEC 11.1 status rules).
public enum WorkspaceStatus: Int, Comparable, Hashable, Sendable {
    /// Being created on its Mac (optimistic row).
    case creating
    /// Its Mac is offline: the agent state is stale and not shown.
    case offline
    /// An agent waits for a permission or an answer.
    case needsYou
    case working
    /// Something new arrived (the Mac's unread flags) since this device last opened it.
    case done
    case idle

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// `seenAt`: when this device last opened the workspace. "Done" stays
    /// cleared until the workspace has newer activity.
    public init(_ workspace: Workspace, isOnline: Bool, isPending: Bool = false, seenAt: Date? = nil) {
        if isPending { self = .creating }
        else if !isOnline { self = .offline }
        else if workspace.needsAttention { self = .needsYou }
        else if workspace.isWorking { self = .working }
        else if workspace.showsUnread(seenAt: seenAt) { self = .done }
        else { self = .idle }
    }
}

extension Workspace {
    /// The agent tab a status line is about: the waiting tab for needs-you,
    /// the working tab for working, else the first agent tab. Falls back to
    /// the first agent tab while the Mac reports no per-tab state.
    public func agentTab(for status: WorkspaceStatus) -> WorkspaceTab? {
        let wanted: WorkspaceTab.AgentStatus? = switch status {
        case .needsYou: .waiting
        case .working: .working
        default: nil
        }
        if let wanted, let tab = tabs.first(where: { $0.agentStatus == wanted }) { return tab }
        return tabs.first(where: \.isAgent)
    }

    /// "feat-cmux-next-ios", else the directory.
    public var place: String { branch ?? directory }
}

/// A run of `WorkspaceInbox.recent`: loose rows, or one Mac workspace group's
/// members under its header.
public struct RecentSection: Hashable, Sendable, Identifiable {
    public var macID: String
    /// Nil: loose rows.
    public var group: MacWorkspaceGroup?
    public var workspaces: [Workspace]
    /// The run's Mac and group, and which run of them it is: never its first row,
    /// so a section keeps its identity (and its rows) when another row moves to
    /// its top. A group can show as two runs for a moment (a row moved in before
    /// the Mac's order arrives): the run's ordinal keeps each id unique.
    public var id: String

    public init(macID: String, group: MacWorkspaceGroup?, workspaces: [Workspace], ordinal: Int = 0) {
        self.macID = macID
        self.group = group
        self.workspaces = workspaces
        id = group.map { "group-\(macID)-\($0.id)-\(ordinal)" } ?? "loose-\(macID)-\(ordinal)"
    }

    /// Consecutive rows of one Mac and one group make one section.
    ///
    /// Each run is found by its ends and takes its rows in one piece: a run of every row is the
    /// list itself, with no row copied. Appended a row at a time, each row of a 10,000-row run
    /// was copied in and the run moved to a larger array a dozen times as it grew: megabytes
    /// of rows for each whole list a busy Mac sent, on the main thread.
    static func runs(_ rows: [Workspace]) -> [RecentSection] {
        var sections: [RecentSection] = []
        var ordinals: [String: Int] = [:]
        var start = rows.startIndex
        while start < rows.endIndex {
            let groupID = rows[start].group?.id
            var end = start + 1
            while end < rows.endIndex, rows[end].macID == rows[start].macID, rows[end].group?.id == groupID { end += 1 }
            let key = "\(rows[start].macID)\u{1F}\(groupID ?? "")"
            let ordinal = ordinals[key, default: 0]
            ordinals[key] = ordinal + 1
            let run = start == rows.startIndex && end == rows.endIndex ? rows : Array(rows[start..<end])
            sections.append(RecentSection(macID: rows[start].macID, group: rows[start].group, workspaces: run, ordinal: ordinal))
            start = end
        }
        return sections
    }
}

/// The Workspaces list for a Mac filter and a search (SPEC 11.1, the
/// "Inbox"): Needs You first, then Recent, then one folded line per Mac
/// whose list is not live (offline, or online but not linked).
public struct WorkspaceInbox: Hashable, Sendable {
    /// A Mac whose workspaces are folded into one line.
    public struct Fold: Hashable, Sendable, Identifiable {
        public enum Reason: Hashable, Sendable {
            /// The Mac is offline; its rows expand in place.
            case offline
            /// Online, but this phone is linked to another Mac, so its list
            /// is not known (live mode). A tap links it.
            case notConnected
            /// Online, nothing known, and the last dial failed (live). A tap retries.
            case failed(String)
        }

        public var mac: MacDevice
        public var reason: Reason
        /// Newest first; empty for `.notConnected` and `.failed` (not known).
        public var workspaces: [Workspace]
        /// Rows always shown (filtered to this Mac, a search, or every Mac asleep).
        public var isForcedOpen: Bool
        public var id: String { mac.id }
    }

    /// How far one online Mac's list can be trusted, from its live data
    /// phase (`MacDataMachine`).
    public enum ListState: Hashable, Sendable {
        /// The Mac's own list on the current link (always, in mock mode).
        case live
        /// Dialing, nothing known yet.
        case loading
        /// Last-known rows; `updating` while the link is connecting.
        case cached(updating: Bool)
        /// Nothing known and the last dial failed.
        case failed(String)
        /// Nothing known and nothing dialing this Mac.
        case notConnected

        public init(_ phase: MacDataMachine.Phase) {
            switch phase {
            case .live, .empty: self = .live
            case .loading: self = .loading
            case .cached(let link): self = .cached(updating: link == .connecting)
            case .failed(let reason): self = .failed(reason)
            case .idle, .offline: self = .notConnected
            }
        }
    }

    /// What the phone sees of the store, for the layout.
    public struct Context: Equatable, Sendable {
        public var pending: Set<String>
        public var seenAt: [String: Date]
        /// Live mode: each Mac's data phase. Nil (mock) treats every list as live.
        public var phases: [String: MacDataMachine.Phase]?

        public init(pending: Set<String> = [], seenAt: [String: Date] = [:], phases: [String: MacDataMachine.Phase]? = nil) {
            self.pending = pending
            self.seenAt = seenAt
            self.phases = phases
        }

        func listState(_ macID: String) -> ListState {
            guard let phases else { return .live }
            return ListState(phases[macID] ?? .idle)
        }
    }

    public var scope: MacScope
    public var needsYou: [Workspace]
    /// Pinned on the Mac (its pinned section), in its pin order.
    public var pinned: [Workspace]
    /// The rest: in the Mac's sidebar order when the phone knows it, else newest first.
    public var recent: [Workspace]
    /// `recent` follows the Mac's sidebar order (a live Mac told it).
    public var isMacOrder: Bool
    /// `recent` in runs as the Mac's sidebar shows them: loose workspaces, and
    /// each workspace group of a Mac under its header (in the Mac's order).
    public var recentSections: [RecentSection]
    public var folds: [Fold]
    public var statuses: [String: WorkspaceStatus]
    /// Recent mixes several Macs, so idle rows name their Mac.
    public var showsMacNames: Bool
    /// A Mac in scope is linking, and there is nothing (cached) to show yet.
    public var isLoading: Bool
    /// An online Mac in scope is linking and its list has not arrived (cached rows may show).
    public var isUpdating: Bool
    /// Rows from a Mac's last-known list (not the Mac's live answer): dimmed,
    /// and their agent state is not shown (it may be stale).
    public var stale: Set<String>
    /// Where the page says every Mac is offline (scope All, every Mac offline, no search), or nil
    /// when it doesn't. The inbox alone decides it, so the page says it once: the list's note over
    /// the rows it kept, or the page's empty state when it kept none. Both drew with nothing kept
    /// (Aziz, TestFlight, 2026-12-04: "the banner is duplicated twice").
    public var asleepNote: AsleepNote?
    /// The one Mac in scope while ``asleepNote`` shows and it is the only one: the page says its
    /// own reason for being offline (``MacOfflineCopy``). Nil with several Macs, each fold then
    /// saying its own.
    public var onlyOfflineMac: MacDevice?

    /// Where ``asleepNote`` shows.
    public enum AsleepNote: Hashable, Sendable {
        /// The list's first item, over the offline Macs' kept rows (their folds, open).
        case overRows
        /// Nothing kept: the page's empty state, in its middle.
        case emptyPage
    }
    /// Every listed row by id (rows, pinned, needs-you and folded): the row
    /// menu finds its workspace without scanning the list.
    var rowsByID: [String: Workspace]
    /// The Macs with rows in Needs You, Pinned or Recent.
    public var rowMacIDs: Set<String>
    /// Each Mac and group's Move Up / Down run (`macOrder(of:)`): its size and ends.
    var moveRuns: [MoveRunKey: MoveRun]

    struct MoveRunKey: Hashable, Sendable {
        var macID: String
        var groupID: String?
    }

    struct MoveRun: Hashable, Sendable {
        var count: Int
        var firstID: String
        var lastID: String
    }

    public init(scope: MacScope, macs: [MacDevice], workspaces: [Workspace], query: String = "",
                context: Context = Context()) {
        self.init(scope: scope, macs: macs, workspaces: workspaces, query: query, context: context, order: nil)
    }

    /// `order`: each workspace's first position in `workspaces`, by id, when the caller has it
    /// already (the memo keeps it for its updates).
    ///
    /// The rows are read where they are, by their positions in `workspaces`, and copied once
    /// into the list each belongs to. A workspace is a large value (its tabs, its screens, a
    /// dozen strings): the lists were filtered one from another, each filter a copy of every
    /// row it kept, eight copies of a 10,000-row list for one inbox, and most of the main
    /// thread's time when a busy Mac's workspaces came and went.
    ///
    /// With no id twice (`order` then has an entry a row), a row's first position is its
    /// own and its status is the one just worked out for it, so neither is looked up by id again;
    /// and a Mac's list state is read once a run of its rows, like its entry. Of the nine times a
    /// whole build hashed each row's id (and twice its Mac's), three are left: the positions, the
    /// statuses and the rows by id, which are what the inbox holds.
    init(scope: MacScope, macs: [MacDevice], workspaces: [Workspace], query: String, context: Context,
         order known: [String: Int]?) {
        let scope = MacFilter.resolve(scope, macs: macs)
        self.scope = scope
        let scoped = macs.filter { scope.macID == nil || $0.id == scope.macID }
        let byID = Dictionary(macs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = Set(scoped.map(\.id))
        let order: [String: Int]
        if let known {
            order = known
        } else {
            var positions: [String: Int] = [:]
            positions.reserveCapacity(workspaces.count)
            for offset in workspaces.indices where positions[workspaces[offset].id] == nil { positions[workspaces[offset].id] = offset }
            order = positions
        }
        // No id twice: each row's position and status are its own (the comment above).
        let unique = order.count == workspaces.count
        // The rows in scope that match the search, as positions in `workspaces`.
        var matching: [Int] = []
        matching.reserveCapacity(workspaces.count)
        // (`unique`) Whether each matching row needs you, in step with `matching`.
        var matchingNeedsYou: [Bool] = []
        if unique { matchingNeedsYou.reserveCapacity(workspaces.count) }
        var runState = ListState.live
        var statuses: [String: WorkspaceStatus] = [:]
        statuses.reserveCapacity(workspaces.count)
        var stale: Set<String> = []
        // One Mac's rows come together: its entry is looked up once a run, not once a row.
        var runMacID: String?
        var runMac: MacDevice?
        var runChosen = false
        for offset in workspaces.indices {
            if workspaces[offset].macID != runMacID {
                runMacID = workspaces[offset].macID
                runMac = byID[workspaces[offset].macID]
                runChosen = chosen.contains(workspaces[offset].macID)
                if unique { runState = context.listState(workspaces[offset].macID) }
            }
            guard runChosen, Self.matches(workspaces[offset], macName: runMac?.name, query) else { continue }
            matching.append(offset)
            let (status, isStale) = unique
                ? Self.status(workspaces[offset], isOnline: runMac?.isOnline ?? false, context: context, state: runState)
                : Self.status(workspaces[offset], isOnline: runMac?.isOnline ?? false, context: context)
            // An id on two Macs: the later row's status stands for both, as it always did.
            statuses[workspaces[offset].id] = status
            if unique { matchingNeedsYou.append(status == .needsYou) }
            if isStale { stale.insert(workspaces[offset].id) }
        }
        self.stale = stale
        var needsYouAt: [Int] = [], pinnedAt: [Int] = [], recentAt: [Int] = []
        recentAt.reserveCapacity(matching.count)
        runMacID = nil
        for (at, offset) in matching.enumerated() {
            if workspaces[offset].macID != runMacID {
                runMacID = workspaces[offset].macID
                runMac = byID[workspaces[offset].macID]
                // (The Mac's own id: `byID` gave the entry of this row's Mac.)
                if unique { runState = context.listState(workspaces[offset].macID) }
            }
            guard let mac = runMac, mac.isOnline else { continue }
            guard unique ? Self.isListed(workspaces[offset], state: runState, context: context)
                : Self.isListed(workspaces[offset], macID: mac.id, context: context) else { continue }
            let rowNeedsYou = unique ? matchingNeedsYou[at] : statuses[workspaces[offset].id] == .needsYou
            if rowNeedsYou {
                needsYouAt.append(offset)
            } else if workspaces[offset].isPinned {
                pinnedAt.append(offset)
            } else {
                recentAt.append(offset)
            }
        }
        needsYou = Self.newestFirst(workspaces, at: needsYouAt, order: order, unique: unique)
        pinned = pinnedAt.map { workspaces[$0] }
            .sorted { ($0.pinIndex ?? .max, order[$0.id] ?? 0) < ($1.pinIndex ?? .max, order[$1.id] ?? 0) }
        recent = Self.newestFirst(workspaces, at: recentAt, order: order, unique: unique)
        isMacOrder = recent.contains { $0.sidebarIndex != nil }
        // Newest first (no Mac order known) shows no groups: its rows are not in runs.
        recentSections = isMacOrder ? RecentSection.runs(recent)
            : recent.isEmpty ? [] : [RecentSection(macID: "", group: nil, workspaces: recent)]
        // Every row of `recent` is one whose status is not needs-you (above).
        moveRuns = Self.moveRuns(of: recent)
        let online = scoped.filter(\.isOnline)
        let asleep = scope == .all && !scoped.isEmpty && online.isEmpty
        let searching = !query.isEmpty
        let folds = scoped.compactMap { mac -> Fold? in
            if !mac.isOnline {
                let rows = Self.newestFirst(workspaces, at: matching.filter { workspaces[$0].macID == mac.id }, order: order, unique: unique)
                guard !rows.isEmpty else { return nil }
                return Fold(mac: mac, reason: .offline, workspaces: rows,
                            isForcedOpen: scope.macID != nil || searching || asleep)
            }
            guard !searching, scope.macID == nil else { return nil }
            // A fold for the one Mac a filter shows is its empty state, not a line.
            switch context.listState(mac.id) {
            case .notConnected: return Fold(mac: mac, reason: .notConnected, workspaces: [], isForcedOpen: false)
            case .failed(let reason): return Fold(mac: mac, reason: .failed(reason), workspaces: [], isForcedOpen: false)
            case .live, .loading, .cached: return nil
            }
        }
        self.folds = folds
        let nothingShown = needsYou.isEmpty && pinned.isEmpty && recent.isEmpty && folds.isEmpty
        asleepNote = (!asleep || searching) ? nil : (nothingShown ? .emptyPage : .overRows)
        onlyOfflineMac = asleepNote != nil && scoped.count == 1 ? scoped.first : nil
        isUpdating = online.contains { mac in
            switch context.listState(mac.id) {
            case .loading, .cached(updating: true): return true
            default: return false
            }
        }
        isLoading = isUpdating && needsYou.isEmpty && pinned.isEmpty && recent.isEmpty && !searching
        showsMacNames = scope == .all && Self.macIDs([recent]).count > 1
        self.statuses = statuses
        var rowIndex: [String: Workspace] = [:]
        rowIndex.reserveCapacity(matching.count)
        for list in [needsYou, pinned, recent] { for index in list.indices { rowIndex[list[index].id] = list[index] } }
        for fold in folds { for ws in fold.workspaces { rowIndex[ws.id] = ws } }
        rowsByID = rowIndex
        rowMacIDs = Self.macIDs([needsYou, pinned, recent])
    }

    /// A matching row's status, and whether it is a last-known (stale) row.
    static func status(_ ws: Workspace, isOnline: Bool, context: Context) -> (WorkspaceStatus, stale: Bool) {
        let pending = context.pending.contains(ws.id)
        if isOnline, !pending, case .cached = context.listState(ws.macID) {
            // Last-known rows: never claim an agent is waiting or working now.
            return (.idle, true)
        }
        return (WorkspaceStatus(ws, isOnline: isOnline, isPending: pending, seenAt: context.seenAt[ws.id]), false)
    }

    /// `status(_:isOnline:context:)` with the row's Mac's list state at hand (`state`).
    static func status(_ ws: Workspace, isOnline: Bool, context: Context, state: ListState) -> (WorkspaceStatus, stale: Bool) {
        let pending = context.pending.contains(ws.id)
        if isOnline, !pending, case .cached = state {
            return (.idle, true)
        }
        return (WorkspaceStatus(ws, isOnline: isOnline, isPending: pending, seenAt: context.seenAt[ws.id]), false)
    }

    /// Whether a matching row of an online Mac is listed (Needs You, Pinned or Recent).
    static func isListed(_ ws: Workspace, macID: String, context: Context) -> Bool {
        isListed(ws, state: context.listState(macID), context: context)
    }

    /// `isListed(_:macID:context:)` with the Mac's list state at hand (`state`).
    static func isListed(_ ws: Workspace, state: ListState, context: Context) -> Bool {
        switch state {
        case .live, .cached: return true
        case .loading, .failed, .notConnected: return context.pending.contains(ws.id)
        }
    }

    /// Whether a row before and after a change sorts alike (`isNewer`, `newestFirst`), its position
    /// aside: a row in its Mac's sidebar order sorts by its place there and not by its time, so a
    /// busy agent's new activity time (every title spinner tick) keeps it where it is.
    /// Its group too: the Mac's order shows a row in its group's run, under that group's header.
    /// `foldAside`: a group that only folded or opened is the same group here (its rows keep their places).
    static func sortsAlike(_ a: Workspace, _ b: Workspace, foldAside: Bool = false) -> Bool {
        guard a.group == b.group || foldAside && onlyFoldDiffers(a.group, b.group) else { return false }
        switch (a.sidebarIndex, b.sidebarIndex) {
        case let (x?, y?): return x == y && a.macID == b.macID
        case (nil, nil):
            return a.hasActivityTime == b.hasActivityTime && (!a.hasActivityTime || a.lastActivityAt == b.lastActivityAt)
                && a.focusOrder == b.focusOrder
        default: return false
        }
    }

    /// Whether two groups of a row are the same group but for this phone's fold of it.
    static func onlyFoldDiffers(_ a: MacWorkspaceGroup?, _ b: MacWorkspaceGroup?) -> Bool {
        guard var a, let b else { return false }
        a.isCollapsed = b.isCollapsed
        return a == b
    }

    /// Newest activity first. A row with no known activity time (live: no
    /// event since the phone connected) goes after every row with one, in
    /// the Mac's focus order, then the Mac's own order.
    /// Rows whose Mac told its sidebar order come first, Mac by Mac in that
    /// order (never interleaved across Macs); the rest newest activity first.
    static func isNewer(_ a: Workspace, _ b: Workspace, order: [String: Int]) -> Bool {
        switch (a.sidebarIndex, b.sidebarIndex) {
        case let (x?, y?): return (a.macID, x) == (b.macID, y) ? (order[a.id] ?? 0) < (order[b.id] ?? 0) : (a.macID, x) < (b.macID, y)
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil): break
        }
        if a.hasActivityTime != b.hasActivityTime { return a.hasActivityTime }
        if a.hasActivityTime, a.lastActivityAt != b.lastActivityAt { return a.lastActivityAt > b.lastActivityAt }
        if a.focusOrder != b.focusOrder { return a.focusOrder > b.focusOrder }
        return (order[a.id] ?? 0) < (order[b.id] ?? 0)
    }

    /// `list` in `isNewer` order, with each row's keys read once (the
    /// comparator looked up two ids per comparison: most of a 500-row inbox).
    static func newestFirst(_ list: [Workspace], order: [String: Int]) -> [Workspace] {
        newestFirst(list, at: Array(list.indices), order: order)
    }

    /// The rows of `list` at `places`, in `isNewer` order: each is copied once, into its place.
    /// `unique`: `order` is `list`'s own and holds no id twice, so a row's position is its place.
    static func newestFirst(_ list: [Workspace], at places: [Int], order: [String: Int], unique: Bool = false) -> [Workspace] {
        struct Key {
            var sidebar: Int?
            var macID: String
            var hasTime: Bool
            var time: Date
            var focus: Int
            var index: Int
        }
        func newer(_ a: Key, _ b: Key) -> Bool {
            switch (a.sidebar, b.sidebar) {
            case let (x?, y?): return (a.macID, x) == (b.macID, y) ? a.index < b.index : (a.macID, x) < (b.macID, y)
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): break
            }
            if a.hasTime != b.hasTime { return a.hasTime }
            if a.hasTime, a.time != b.time { return a.time > b.time }
            if a.focus != b.focus { return a.focus > b.focus }
            return a.index < b.index
        }
        var keyed = places.map { place in
            (key: Key(sidebar: list[place].sidebarIndex, macID: list[place].macID, hasTime: list[place].hasActivityTime,
                      time: list[place].lastActivityAt, focus: list[place].focusOrder,
                      index: unique ? place : order[list[place].id] ?? 0),
             place: place)
        }
        // Already in order (the Mac's own, as its list arrives): nothing to sort.
        var inOrder = true
        for index in keyed.indices.dropFirst() where newer(keyed[index].key, keyed[index - 1].key) {
            inOrder = false
            break
        }
        if !inOrder { keyed.sort { newer($0.key, $1.key) } }
        return keyed.map { list[$0.place] }
    }

    /// Search matches the name, branch, directory, Mac name and agent tabs' titles.
    static func matches(_ workspace: Workspace, macName: String?, _ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        var fields = [workspace.title, workspace.branch ?? "", workspace.directory, macName ?? ""]
        // From what every workspace keeps in memory of its tabs: a search reads no row back from disk.
        for tab in workspace.tabStubs where tab.isAgent {
            if let title = tab.agentTitle { fields.append(title) }
            if let task = tab.agentTask { fields.append(task) }
        }
        return fields.contains { $0.localizedStandardContains(query) }
    }

    public var isEmpty: Bool { needsYou.isEmpty && pinned.isEmpty && recent.isEmpty && folds.isEmpty }

    /// Which list a matching, listed row goes in.
    private enum Place: Equatable {
        case needsYou, pinned, recent
    }

    private static func place(_ ws: Workspace, _ status: WorkspaceStatus) -> Place {
        status == .needsYou ? .needsYou : ws.isPinned ? .pinned : .recent
    }

    private static func pinOrder(_ a: Workspace, _ b: Workspace, order: [String: Int]) -> Bool {
        (a.pinIndex ?? .max, order[a.id] ?? 0) < (b.pinIndex ?? .max, order[b.id] ?? 0)
    }

    /// The inbox after rows `ids` changed in place: each is at the same position of `new` as of
    /// `old` (the store's in-place change), on the same Mac. O(changed rows) apart from moving a
    /// row inside its list: a busy Mac changes a few rows a frame, and a whole build ran for each.
    /// False (and `self` part-changed: patch a copy) when a change needs a whole build: a row of
    /// an offline Mac (its fold), a move in the Mac's sidebar order, a change of that order, a
    /// change of a row's workspace group (its fold, name or color too).
    /// `order`: each workspace's first position in the list, by id, as `init` reads it.
    /// What an update did beyond changing rows in place.
    struct PatchResult: Equatable {
        /// A row moved within its list or changed lists.
        var moved = false
        /// A row changed lists, or left or joined the lists.
        var membership = false
        /// Rows at the ends of a Move Up / Down run, before or after (their menu changes).
        var runEnds: Set<String> = []
        /// The recent rows' ids as they were before the first row moved (nil: none moved, so
        /// they are in the order they were).
        var recentBeforeMoves: [String]?
        /// Rows of the lists and sections read to find the changed ones (tests: O(changed) per update).
        var searched = 0
        /// A row's workspace group folded or opened (this phone's fold, `WorkspaceGroupFolds`): its
        /// run's header shows it, so the list's model is built again.
        var folded = false
    }

    /// Each row's state before the change is the one the lists hold (`rowsByID`), not a copy of
    /// the store's rows as they were: a memo that kept those rows made the store copy its whole
    /// list for the next row it wrote in place, and released the copy before it, 10,000 rows a
    /// frame on a busy Mac (2026-12-05).
    mutating func patch(ids: Set<String>, new: [Workspace], order: [String: Int],
                        macs: [MacDevice], query: String, context: Context) -> PatchResult? {
        let byID = Dictionary(macs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var moved = false
        var membership = false
        // A row the Mac places left or joined `recent`: whether it is in the Mac's order is read again.
        var placedMoved = false
        // Whether the Mac-order sections follow each row that leaves or joins `recent` here (a
        // row out of a run that keeps others, a row into a run beside it). Once one cannot, they
        // are made again from the list: that copied every row of it, and released every row of
        // the sections before, for each agent that asked or was answered (6 ms of an update at
        // 10,000 rows, 2026-12-05).
        var sectionsInStep = isMacOrder
        // Rows that only change in place, by their list: written in one pass over each list after
        // the loop. A busy Mac changes dozens of rows a frame, and finding each one by a scan of
        // the list made an update cost rows changed x rows listed.
        var replaced: [Place: [String: Workspace]] = [:]
        var recentBeforeMoves: [String]?
        var searched = 0
        var folded = false
        for id in ids {
            guard let position = order[id], position < new.count, new[position].id == id else { return nil }
            let ws = new[position]
            // Not in scope: in no list before or after.
            guard scope.macID == nil || scope.macID == ws.macID, let mac = byID[ws.macID] else { continue }
            guard mac.isOnline else { return nil }
            guard let was = rowsByID[id] else {
                // In no list. A row a search left out and still leaves out changes nothing; any
                // other (one that joins the lists) builds whole.
                if statuses[id] == nil, !Self.matches(ws, macName: mac.name, query) { continue }
                return nil
            }
            guard was.macID == ws.macID else { return nil }
            // Any other change of the row's group (another group, its name or color) builds whole. The
            // group's header and the rows it shows read the section's group, not the rows': swapping
            // only the member rows left a tapped header on its old fold, so Collapse / Expand Workspace
            // Group did nothing (2026-12-03). A fold alone keeps every row in its place and list, and
            // each run's group is read again from its first row below, as `RecentSection.runs` reads
            // it. A whole build for each fold was 6 ms at 5,000 rows (list bench, 2026-12-20).
            if (was.sidebarIndex == nil) != (ws.sidebarIndex == nil) { return nil }
            if was.group != ws.group {
                guard Self.onlyFoldDiffers(was.group, ws.group) else { return nil }
                folded = true
            }
            let oldStatus = statuses[id]
            let matches = Self.matches(ws, macName: mac.name, query)
            var newStatus: WorkspaceStatus?
            if matches {
                let (status, isStale) = Self.status(ws, isOnline: true, context: context)
                newStatus = status
                statuses[id] = status
                if isStale { stale.insert(id) } else { stale.remove(id) }
            } else {
                statuses[id] = nil
                stale.remove(id)
            }
            let listed = Self.isListed(ws, macID: mac.id, context: context)
            let from = listed ? oldStatus.map { Self.place(was, $0) } : nil
            let to = listed ? newStatus.map { Self.place(ws, $0) } : nil
            if from == nil, to == nil { continue }
            if from == to, let to {
                let samePlace: Bool
                switch to {
                case .pinned: samePlace = was.pinIndex == ws.pinIndex
                case .needsYou, .recent: samePlace = Self.sortsAlike(was, ws, foldAside: true)
                }
                if samePlace {
                    replaced[to, default: [:]][id] = ws
                    rowsByID[id] = ws
                    continue
                }
            }
            // It leaves its list, joins another, or moves within one. A row the Mac does not place
            // sorts by its time after the placed ones, and moves like a row of a newest-first list
            // (the sections are made again below). A row the Mac places moves here only into or
            // out of Needs You with its place in the Mac's order kept: every other row is then
            // still in that order, so it leaves it, or joins it at its own place. An agent that
            // asks or is answered was a whole build each time, every row of a long list read
            // again (17 ms at 10,000 rows, 2026-12-05). A move in the Mac's own order builds
            // whole: it changes the places of the rows between, and no list is in order until
            // every one of them is in.
            if ws.sidebarIndex != nil, from == .recent || to == .recent {
                guard was.sidebarIndex == ws.sidebarIndex, from == .needsYou || to == .needsYou else { return nil }
                placedMoved = true
            }
            if recentBeforeMoves == nil { recentBeforeMoves = recent.map(\.id) }
            if from == .recent, sectionsInStep { sectionsInStep = removeFromSections(was, order: order, searched: &searched) }
            if let from { remove(was, from: from, order: order, searched: &searched) }
            if let to {
                let index = insert(ws, into: to, order: order)
                if to == .recent, sectionsInStep { sectionsInStep = insertIntoSections(ws, at: index) }
                rowsByID[id] = ws
            } else {
                rowsByID[id] = nil
            }
            moved = true
            if from != to { membership = true }
        }
        if placedMoved, isMacOrder != recent.contains(where: { $0.sidebarIndex != nil }) {
            isMacOrder.toggle()
            sectionsInStep = false
        }
        // The sections are written too when no row moved, or when they kept in step with the
        // rows that did (they are not made again from the list below).
        let keptSections = !moved || (isMacOrder && sectionsInStep)
        for (place, rows) in replaced where !rows.isEmpty {
            replace(rows, in: place, sections: keptSections, order: order, searched: &searched)
        }
        if !isMacOrder {
            recentSections = recent.isEmpty ? [] : [RecentSection(macID: "", group: nil, workspaces: recent)]
        } else if moved, !sectionsInStep {
            recentSections = RecentSection.runs(recent)
        } else if folded {
            // Each run shows its first row's group (`RecentSection.runs`): the fold just written.
            for s in recentSections.indices where recentSections[s].group != nil {
                recentSections[s].group = recentSections[s].workspaces.first?.group
            }
        }
        var result = PatchResult(moved: moved, membership: membership, recentBeforeMoves: recentBeforeMoves, searched: searched,
                                 folded: folded)
        if moved {
            // (Every row of `recent` is one whose status is not needs-you: `place`.)
            let runs = Self.moveRuns(of: recent)
            for key in Set(runs.keys).union(moveRuns.keys) where runs[key] != moveRuns[key] {
                for run in [runs[key], moveRuns[key]] {
                    if let run { result.runEnds.formUnion([run.firstID, run.lastID]) }
                }
            }
            moveRuns = runs
        }
        if membership {
            // Read from the lists as they are: joining them copied every row for each row that
            // changed lists (5 ms of an update at 10,000 rows, 2026-12-05).
            rowMacIDs = Self.macIDs([needsYou, pinned, recent])
            showsMacNames = scope == .all && Self.macIDs([recent]).count > 1
            // As `init` reads it: loading only while an online Mac in scope waits for its first answer.
            let firstAnswerPending = macs.contains { mac in
                (scope.macID == nil || mac.id == scope.macID) && mac.isOnline && context.listState(mac.id) == .loading
            }
            isLoading = firstAnswerPending && needsYou.isEmpty && pinned.isEmpty && recent.isEmpty && query.isEmpty
        }
        return result
    }

    /// Writes `rows` (by id) over the rows they replace in `place`'s list, each found where its
    /// sort key puts it (`index(of:in:sortedBy:)`). `sections`: the Mac-order sections too (not
    /// when the caller builds them again from the list). Each row is one it replaces with its sort
    /// key unchanged (`patch`'s same place), so the list stays in its order.
    ///
    /// Each list was walked whole, its ids looked up in `rows`, and `recent` a second time in its
    /// sections: 1.4 ms an update at 5,000 rows on the simulator and 3.9 ms on an iPhone 16 Plus,
    /// for the 8 rows a frame a busy Mac changed (list bench, 2026-12-20).
    private mutating func replace(_ rows: [String: Workspace], in place: Place, sections: Bool,
                                  order: [String: Int], searched: inout Int) {
        let before = Self.sortOrder(of: place, order: order)
        func write(_ list: inout [Workspace]) {
            for ws in rows.values {
                if let index = Self.index(of: ws, in: list, sortedBy: before, searched: &searched) { list[index] = ws }
            }
        }
        switch place {
        case .needsYou: write(&needsYou)
        case .pinned: write(&pinned)
        case .recent:
            // A section of every row of `recent` holds the list's own storage (`RecentSection.runs`
            // keeps a run of every row whole, and newest first is one such section): written while
            // the section held it, the list was copied whole, every row of it, for each update.
            let whole = recentSections.count == 1 && recentSections[0].workspaces.count == recent.count
            if whole { recentSections[0].workspaces = [] }
            write(&recent)
            if whole {
                recentSections[0].workspaces = recent
                return
            }
            guard sections, isMacOrder else { return }
            for ws in rows.values {
                if let at = sectionPosition(of: ws, order: order, searched: &searched) {
                    recentSections[at.section].workspaces[at.index] = ws
                }
            }
        }
    }

    private mutating func remove(_ ws: Workspace, from place: Place, order: [String: Int], searched: inout Int) {
        let before = Self.sortOrder(of: place, order: order)
        switch place {
        case .needsYou: if let index = Self.index(of: ws, in: needsYou, sortedBy: before, searched: &searched) { needsYou.remove(at: index) }
        case .pinned: if let index = Self.index(of: ws, in: pinned, sortedBy: before, searched: &searched) { pinned.remove(at: index) }
        case .recent: if let index = Self.index(of: ws, in: recent, sortedBy: before, searched: &searched) { recent.remove(at: index) }
        }
    }

    /// The order `place`'s list is kept in: `init` sorts it so, and `insert` puts each row where it
    /// goes in it. With no id twice (`patch` runs only then) `order` makes it a total order.
    private static func sortOrder(of place: Place, order: [String: Int]) -> (Workspace, Workspace) -> Bool {
        place == .pinned ? { pinOrder($0, $1, order: order) } : { isNewer($0, $1, order: order) }
    }

    /// Where row `ws` is in `list` (sorted by `before`; `ws` as the list holds it, or with the same
    /// sort key): by binary search, checked by id. A row not where its key puts it (no list should
    /// hold one) is found by a scan, as every row was before. `searched`: the rows read.
    private static func index(of ws: Workspace, in list: [Workspace], sortedBy before: (Workspace, Workspace) -> Bool,
                              searched: inout Int) -> Int? {
        if let index = sortedIndex(of: ws, in: list, sortedBy: before, searched: &searched) { return index }
        searched += list.count
        return list.firstIndex { $0.id == ws.id }
    }

    /// `index(of:in:sortedBy:searched:)` without the scan: nil when the row is not where its key puts it.
    private static func sortedIndex(of ws: Workspace, in list: [Workspace], sortedBy before: (Workspace, Workspace) -> Bool,
                                    searched: inout Int) -> Int? {
        var low = 0, high = list.count
        while low < high {
            let mid = (low + high) / 2
            searched += 1
            if before(list[mid], ws) { low = mid + 1 } else { high = mid }
        }
        return low < list.count && list[low].id == ws.id ? low : nil
    }

    /// Where row `ws` of `recent` is in the Mac-order sections, which are `recent` in runs: its run
    /// is the last whose first row does not sort after it, and the row is found in that run as in
    /// a list. A scan of every run when it is not there (no section should miss it).
    private func sectionPosition(of ws: Workspace, order: [String: Int], searched: inout Int) -> (section: Int, index: Int)? {
        let before = Self.sortOrder(of: .recent, order: order)
        var low = 0, high = recentSections.count
        while low < high {
            let mid = (low + high) / 2
            searched += 1
            if let first = recentSections[mid].workspaces.first, before(ws, first) { high = mid } else { low = mid + 1 }
        }
        if low > 0, let index = Self.sortedIndex(of: ws, in: recentSections[low - 1].workspaces, sortedBy: before, searched: &searched) {
            return (low - 1, index)
        }
        for s in recentSections.indices {
            searched += recentSections[s].workspaces.count
            if let index = recentSections[s].workspaces.firstIndex(where: { $0.id == ws.id }) { return (s, index) }
        }
        return nil
    }

    /// The Move Up / Down runs of `recent` (rows whose status is not needs-you, as every row of
    /// that list is): each Mac and group's row count and its first and last row.
    private static func moveRuns(of recent: [Workspace]) -> [MoveRunKey: MoveRun] {
        var runs: [MoveRunKey: MoveRun] = [:]
        // Consecutive rows of one Mac and group (the Mac's order keeps them together) share a
        // run: its entry is read once, and written when the run of rows ends.
        var open: (key: MoveRunKey, run: MoveRun)?
        for index in recent.indices {
            let groupID = recent[index].group?.id
            if let current = open, current.key.macID == recent[index].macID, current.key.groupID == groupID {
                open?.run.count += 1
                open?.run.lastID = recent[index].id
                continue
            }
            if let current = open { runs[current.key] = current.run }
            let key = MoveRunKey(macID: recent[index].macID, groupID: groupID)
            if var run = runs[key] {
                run.count += 1
                run.lastID = recent[index].id
                open = (key, run)
            } else {
                open = (key, MoveRun(count: 1, firstID: recent[index].id, lastID: recent[index].id))
            }
        }
        if let current = open { runs[current.key] = current.run }
        return runs
    }

    /// The Macs of the lists' rows: a Mac's rows come together, so a row of the Mac before it adds nothing.
    private static func macIDs(_ lists: [[Workspace]]) -> Set<String> {
        var found: Set<String> = []
        var last: String?
        for list in lists {
            for index in list.indices where list[index].macID != last {
                last = list[index].macID
                found.insert(list[index].macID)
            }
        }
        return found
    }

    /// Takes row `ws` (as `recent` holds it) out of the Mac-order sections. True when they are then what
    /// `RecentSection.runs` makes of `recent` without the row: its run keeps other rows, so no
    /// run ends, none joins the one after it, and each keeps its ordinal. False: build them again.
    private mutating func removeFromSections(_ ws: Workspace, order: [String: Int], searched: inout Int) -> Bool {
        guard let at = sectionPosition(of: ws, order: order, searched: &searched),
              recentSections[at.section].workspaces.count > 1 else { return false }
        recentSections[at.section].workspaces.remove(at: at.index)
        // A run reads its group from its first row (`runs`).
        if at.index == 0 { recentSections[at.section].group = recentSections[at.section].workspaces[0].group }
        return true
    }

    /// Puts `ws`, now at `index` of `recent`, into the Mac-order sections. True when they are then
    /// what `RecentSection.runs` makes of `recent`: the row before it is of its Mac and group (it
    /// joins that row's run after it), or else the row after it is (it becomes that run's first
    /// row, and the run reads its group from it, as `runs` does). A row with neither starts a run
    /// of its own, which can split one and renumbers the runs after it: false, build them again.
    private mutating func insertIntoSections(_ ws: Workspace, at index: Int) -> Bool {
        func isBeside(_ other: Workspace) -> Bool { other.macID == ws.macID && other.group?.id == ws.group?.id }
        let joinsBefore = index > 0 && isBeside(recent[index - 1])
        guard joinsBefore || (index + 1 < recent.count && isBeside(recent[index + 1])) else { return false }
        // The sections hold `recent` without the row: the row before it is at `index - 1` of
        // them, the row after it at `index`.
        var first = 0
        for s in recentSections.indices {
            let count = recentSections[s].workspaces.count
            if joinsBefore, index - 1 < first + count {
                recentSections[s].workspaces.insert(ws, at: index - first)
                return true
            }
            if !joinsBefore, index < first + count {
                // The row after it starts this run: a run's rows are of one Mac and group, and
                // the row before `ws` is of another.
                guard index == first else { return false }
                recentSections[s].workspaces.insert(ws, at: 0)
                recentSections[s].group = ws.group
                return true
            }
            first += count
        }
        return false
    }

    /// Into its sorted place (binary search with the list's own order): the index it is then at.
    @discardableResult
    private mutating func insert(_ ws: Workspace, into place: Place, order: [String: Int]) -> Int {
        func index(_ list: [Workspace], _ before: (Workspace, Workspace) -> Bool) -> Int {
            var low = 0, high = list.count
            while low < high {
                let mid = (low + high) / 2
                if before(list[mid], ws) { low = mid + 1 } else { high = mid }
            }
            return low
        }
        let at: Int
        switch place {
        case .needsYou:
            at = index(needsYou) { Self.isNewer($0, $1, order: order) }
            needsYou.insert(ws, at: at)
        case .pinned:
            at = index(pinned) { Self.pinOrder($0, $1, order: order) }
            pinned.insert(ws, at: at)
        case .recent:
            at = index(recent) { Self.isNewer($0, $1, order: order) }
            recent.insert(ws, at: at)
        }
        return at
    }

    /// The rows Move Up / Down moves among: a pinned workspace's Mac's pinned tiles in
    /// their order (T45, Aziz: "Everything should be allowed by default."), else the
    /// unpinned rows of the workspace's Mac, in its order.
    public func macOrder(of workspace: Workspace) -> [Workspace] {
        if workspace.isPinned { return pinned.filter { $0.macID == workspace.macID } }
        // Within its own group (or among the loose rows): Move Up / Down never changes the group.
        return recent.filter { $0.macID == workspace.macID && $0.group?.id == workspace.group?.id && status($0) != .needsYou }
    }

    /// One Mac's live rows as its sidebar shows them (pinned first, then the
    /// rest in its order), for Close Other / Above / Below.
    public func macSidebar(_ macID: String) -> [Workspace] {
        (needsYou + pinned + recent).filter { $0.macID == macID && status($0) != .creating }
            .sorted { a, b in
                if a.isPinned != b.isPinned { return a.isPinned }
                if a.isPinned { return (a.pinIndex ?? .max) < (b.pinIndex ?? .max) }
                return Self.isNewer(a, b, order: [:])
            }
    }

    public func status(_ workspace: Workspace) -> WorkspaceStatus { statuses[workspace.id] ?? .idle }

    /// A listed row by id.
    public func workspace(_ id: String) -> Workspace? { rowsByID[id] }

    /// Whether Move Workspace Up / Down apply (`macOrder(of:)` has another row
    /// before / after it), from the precomputed runs: O(1) per unpinned row.
    public func moves(of workspace: Workspace) -> (up: Bool, down: Bool) {
        if workspace.isPinned {
            // Pinned tiles are few: their run is read from the list.
            let order = macOrder(of: workspace)
            guard order.count > 1, order.contains(where: { $0.id == workspace.id }) else { return (false, false) }
            return (order.first?.id != workspace.id, order.last?.id != workspace.id)
        }
        guard let run = moveRuns[MoveRunKey(macID: workspace.macID, groupID: workspace.group?.id)],
              run.count > 1 else { return (false, false) }
        return (run.firstID != workspace.id, run.lastID != workspace.id)
    }

    /// "2 need you", for the navigation subtitle.
    public var needsYouCount: Int { needsYou.count }
}

extension WorkspaceInbox {
    /// One inbox per change of its inputs: the list's body reads it several
    /// times per pass (rows, subtitle, refresh state, animations), and a pass
    /// that changed nothing it reads (a sheet, the search field) builds nothing.
    /// The equality check is cheap when nothing changed: an unchanged array
    /// compares by its storage.
    public final class Memo {
        public struct Input: Equatable {
            public var scope: MacScope
            public var macs: [MacDevice]
            public var workspaces: [Workspace]
            /// The store's revision of `workspaces` (`AppStore.workspacesRevision`):
            /// when both inputs carry one, it stands in for comparing every workspace.
            public var workspacesRevision: Int?
            public var query: String
            public var context: Context
            /// The store's rows changed in place since a revision (`AppStore.rowsChanged(since:)`
            /// at the memo's `revision`): the memo updates those rows of its last inbox instead
            /// of building a new one. Not part of the input's equality.
            public var changedRows: (since: Int, ids: Set<String>)?
            /// The rows the store spliced in and out since the memo's revision (`AppStore.rowSplice(since:)`): the
            /// inbox is built whole, and its update is told (`lastPatch`). Not part of the input's equality.
            public var splice: RowSplice?

            public init(scope: MacScope, macs: [MacDevice], workspaces: [Workspace], workspacesRevision: Int? = nil,
                        query: String = "", context: Context = Context(), changedRows: (since: Int, ids: Set<String>)? = nil,
                        splice: RowSplice? = nil) {
                self.scope = scope
                self.macs = macs
                self.workspaces = workspaces
                self.workspacesRevision = workspacesRevision
                self.query = query
                self.context = context
                self.changedRows = changedRows
                self.splice = splice
            }

            public static func == (a: Self, b: Self) -> Bool {
                guard a.scope == b.scope, a.query == b.query, a.macs == b.macs, a.context == b.context else { return false }
                if let x = a.workspacesRevision, let y = b.workspacesRevision { return x == y }
                return a.workspaces == b.workspaces
            }
        }

        /// The last input and its inbox. The input is kept without its rows when a revision
        /// stands in for them (`kept`).
        private var last: (input: Input, inbox: WorkspaceInbox)?
        /// How many rows the last input had.
        private var lastCount = 0
        /// Each workspace's first position in the last input's list, by id; nil with an id twice.
        private var order: [String: Int]?
        private var lastIDs: [String] = []
        /// The last input's positions by id: its keys are the set of its ids.
        private var lastPositions: [String: Int] = [:]
        private var lastNeedsYou: [String] = []
        /// How many inboxes this memo built or updated: the list's model follows it.
        public private(set) var builds = 0
        /// Whole builds, and updates of only the changed rows (tests).
        public private(set) var wholeBuilds = 0
        public private(set) var patches = 0
        /// Rows read to make inboxes: a whole build reads every row, an update the changed ones.
        public private(set) var rowsEvaluated = 0
        /// Rows of the last inbox's lists read to find the rows an update changed (tests: an update
        /// finds each changed row where its order puts it, not by a walk of every list).
        public private(set) var rowsSearched = 0
        /// The store revision of the last inbox (`AppStore.rowsChanged(since:)` reads from it).
        public var revision: Int? { last?.input.workspacesRevision }
        /// The rows the last inbox changed in place, when it was an update that kept every row's
        /// list and place (no row moved): the list's model redraws those alone. Nil otherwise.
        public private(set) var lastPatchedRows: Set<String>?
        /// The last inbox's update, when it was one: its changed rows, whether one moved within
        /// its list (none changed lists), and the Move Up / Down run ends it changed. The list's
        /// model moves and redraws those rows alone. Nil after a whole build or a change of lists.
        struct Patch: Equatable {
            var rows: Set<String>
            var moved: Bool
            var runEnds: Set<String>
            /// A group folded or opened (`PatchResult.folded`): its runs' headers and the rows they show changed.
            var folded = false
            /// A whole build after the store spliced rows in and out (`WorkspaceInbox.splicePatch`): the rows that
            /// came and went. `rows` are those to model again.
            var inserted: Set<String> = []
            var removed: Set<String> = []
            var spliced = false
        }
        private(set) var lastPatch: Patch?
        /// Changes when rows come or go (the store's set of workspace ids), not
        /// when they only reorder or a row's content changes: the list animates
        /// on it, and a live reorder moves rows in place without animating.
        public private(set) var workspaceIDsKey = 0
        /// Changes when the Needs You rows change.
        public private(set) var needsYouKey = 0

        public init() {}

        public func inbox(_ input: Input) -> WorkspaceInbox {
            if let last, last.input == input { return last.inbox }
            if let patched = patched(input) {
                builds += 1
                patches += 1
                last = (kept(input), patched)
                return patched
            }
            lastPatchedRows = nil
            lastPatch = nil
            var positions: [String: Int] = [:]
            positions.reserveCapacity(input.workspaces.count)
            var repeated = false
            // Last row first, one write a row: an id's first row is the one left standing.
            var offset = input.workspaces.count
            while offset > 0 {
                offset -= 1
                if positions.updateValue(offset, forKey: input.workspaces[offset].id) != nil { repeated = true }
            }
            let inbox = WorkspaceInbox(scope: input.scope, macs: input.macs, workspaces: input.workspaces, query: input.query,
                                       context: input.context, order: positions)
            builds += 1
            wholeBuilds += 1
            rowsEvaluated += input.workspaces.count
            order = repeated ? nil : positions
            // The ids in order, read where the rows are (walking the rows copied each one), and
            // the set of them from the positions just made: the same ids when as many of them
            // as before are all ones the last positions held.
            var same = lastIDs.count == input.workspaces.count
            if same {
                for offset in lastIDs.indices where lastIDs[offset] != input.workspaces[offset].id {
                    same = false
                    break
                }
            }
            if !same {
                var ids: [String] = []
                ids.reserveCapacity(input.workspaces.count)
                for offset in input.workspaces.indices { ids.append(input.workspaces[offset].id) }
                lastIDs = ids
                if positions.count != lastPositions.count || !ids.allSatisfy({ lastPositions[$0] != nil }) {
                    workspaceIDsKey &+= 1
                }
                lastPositions = positions
            }
            let needsYou = inbox.needsYou.map(\.id)
            if needsYou != lastNeedsYou {
                lastNeedsYou = needsYou
                needsYouKey &+= 1
            }
            // The inbox this one replaces, held past the memo's own hold on it (`letGo`).
            var replaced = last?.inbox
            // Rows the store spliced in and out, and nothing else of the input changed: the Metal list's model splices them.
            if let splice = input.splice, let lastInput = last?.input, let old = replaced,
               splice.revision == input.workspacesRevision, lastInput.workspacesRevision.map({ $0 &+ 1 }) == splice.revision,
               lastInput.scope == input.scope, lastInput.query == input.query, lastInput.macs == input.macs,
               lastInput.context == input.context {
                lastPatch = WorkspaceInbox.splicePatch(from: old, to: inbox, splice: splice)
            }
            last = (kept(input), inbox)
            Self.letGo(&replaced)
            return inbox
        }

        /// Lets a long list's replaced inbox go off the main thread. The memo's was the last hold
        /// on its lists and indexes: three lists of every row, the rows by id and each row's
        /// status, some 30,000 rows and 20,000 strings to release and megabytes to give back, a
        /// few milliseconds of the main thread for each whole list a busy Mac sent.
        private static func letGo(_ inbox: inout WorkspaceInbox?) {
            guard let held = inbox, held.rowsByID.count >= 1_000 else { return }
            inbox = nil
            Task.detached(priority: .utility) { _ = held }
        }

        /// `input` as the memo keeps it: without its rows when it carries the store's revision,
        /// which is what the next input is compared by. The memo's hold on the store's rows made
        /// the store copy all of them for the next row it wrote in place (`patch`).
        private func kept(_ input: Input) -> Input {
            lastCount = input.workspaces.count
            guard input.workspacesRevision != nil else { return input }
            var input = input
            input.workspaces = []
            return input
        }

        /// The last inbox with only the store's changed rows updated, when nothing else of the
        /// input changed (scope, Macs, search, context) and the memo saw the revision they
        /// changed since; nil: build it whole.
        private func patched(_ input: Input) -> WorkspaceInbox? {
            guard let order, let changes = input.changedRows, let lastInput = last?.input,
                  let previous = lastInput.workspacesRevision,
                  changes.since == previous, input.workspacesRevision != nil,
                  lastInput.scope == input.scope, lastInput.query == input.query, lastInput.macs == input.macs,
                  lastInput.context == input.context, lastCount == input.workspaces.count,
                  var inbox = last?.inbox else { return nil }
            // What the update is compared with after it, read before it: the last inbox is then
            // the memo's only hold on its rows, so the update writes them in place. Updating a
            // copy copied every list and index of the inbox each time (the memo held the other).
            let before = (needsYou: inbox.needsYou.map(\.id), pinned: inbox.pinned.map(\.id),
                          recent: inbox.recent.count, moveRuns: inbox.moveRuns, showsMacNames: inbox.showsMacNames)
            last = nil
            guard let result = inbox.patch(ids: changes.ids, new: input.workspaces, order: order,
                                           macs: input.macs, query: input.query, context: input.context) else { return nil }
            rowsEvaluated += changes.ids.count
            rowsSearched += result.searched
            // A fold changes its run's header and hides or shows its rows: the Metal list's model folds that run
            // (`WorkspacesListFoldPatch`), the UIKit list's builds whole.
            lastPatch = result.membership || inbox.showsMacNames != before.showsMacNames ? nil
                : Patch(rows: changes.ids, moved: result.moved, runEnds: result.runEnds, folded: result.folded)
            // A row that moved or changed lists changes the sections: the list's model is built again.
            let sameShape = inbox.needsYou.map(\.id) == before.needsYou
                && inbox.pinned.map(\.id) == before.pinned
                && inbox.recent.count == before.recent
                && inbox.moveRuns == before.moveRuns
                && inbox.showsMacNames == before.showsMacNames
            let sameOrder = result.recentBeforeMoves.map { Self.sameOrder(inbox.recent, $0, changed: changes.ids) } ?? true
            lastPatchedRows = sameShape && sameOrder && !result.folded ? changes.ids : nil
            let needsYou = inbox.needsYou.map(\.id)
            if needsYou != lastNeedsYou {
                lastNeedsYou = needsYou
                needsYouKey &+= 1
            }
            return inbox
        }

        /// Whether `a` and `b` list the same ids in the same order, checking only where a changed
        /// row was or is (an update that kept every row's place moves none).
        private static func sameOrder(_ a: [Workspace], _ b: [String], changed: Set<String>) -> Bool {
            guard a.count == b.count else { return false }
            for (x, y) in zip(a, b) where changed.contains(x.id) || changed.contains(y) {
                if x.id != y { return false }
            }
            return true
        }
    }
}

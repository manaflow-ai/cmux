public import CmuxNextAgentActivity
public import CmuxNextCompat
public import CmuxNextSidebar
public import Foundation
public import Observation

/// The person's marks on the Priority view's chats, kept on this Mac: pinned, read, snoozed,
/// archived and dragged to a place, and whether the view is folded. A read or snooze mark holds
/// for the lane state it was made on (its `stamp`): when the chat moves on (a new question, a new
/// result) it shows again.
@Observable @MainActor
public final class AgentPriorityMarks {
    public static let shared = AgentPriorityMarks(defaults: .standard, rows: WorkspaceRowChanges())

    public nonisolated struct State: Codable, Hashable, Sendable {
        public var pinned: Set<String> = []
        /// Session id to the stamp of the state the person marked read.
        public var read: [String: String] = [:]
        /// Session id to the stamp it was snoozed on and until when.
        public var snoozed: [String: Snooze] = [:]
        /// Archived from the view; acpmux hides it from its lists too.
        public var archived: Set<String> = []
        public var collapsed = false
        /// The Archived fold is open (folded by default).
        public var archivedOpen = false
        /// Session id to the place (0 is the top) the person dragged it to: it shows there until
        /// they drag it again, whatever its state (Leo 2026-10-21).
        public var placed: [String: Int] = [:]
        /// The filter chip picked while `sidebar.priorityView.filters` is on.
        public var filter: SidebarPriorityFilter = .all

        public nonisolated struct Snooze: Codable, Hashable, Sendable {
            public var stamp: String
            public var until: Date
        }

        public init() {}

        enum CodingKeys: String, CodingKey { case pinned, read, snoozed, archived, collapsed, placed, archivedOpen, filter }

        /// Each mark may be missing: marks saved by an older build still load.
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            pinned = try c.decodeIfPresent(Set<String>.self, forKey: .pinned) ?? []
            read = try c.decodeIfPresent([String: String].self, forKey: .read) ?? [:]
            snoozed = try c.decodeIfPresent([String: Snooze].self, forKey: .snoozed) ?? [:]
            archived = try c.decodeIfPresent(Set<String>.self, forKey: .archived) ?? []
            collapsed = try c.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false
            archivedOpen = try c.decodeIfPresent(Bool.self, forKey: .archivedOpen) ?? false
            placed = try c.decodeIfPresent([String: Int].self, forKey: .placed) ?? [:]
            // A filter a later build added reads as All here.
            filter = (try? c.decodeIfPresent(SidebarPriorityFilter.self, forKey: .filter)) ?? .all
        }

        public func isSnoozed(_ id: String, stamp: String, now: Date) -> Bool {
            guard let snooze = snoozed[id] else { return false }
            return snooze.stamp == stamp && now < snooze.until
        }

        /// Whether session `id` has the same marks here as in `other`.
        func sameMarks(_ id: String, as other: State) -> Bool {
            pinned.contains(id) == other.pinned.contains(id) && archived.contains(id) == other.archived.contains(id)
                && read[id] == other.read[id] && snoozed[id] == other.snoozed[id] && placed[id] == other.placed[id]
        }
    }

    /// Every mark, for a reader of all of them (the Priority view, the Dock menu). A setter writes it only when
    /// the mark changes, so an equal write wakes no reader.
    public private(set) var state: State {
        didSet { if state != oldValue { save() } }
    }

    /// Each chat's read stamp (`state.read`), one observed cell per chat: a sidebar row reads only its own chats'
    /// marks (``readStamp(_:)``), so marking one chat read maps only the rows that show it, not every row.
    @ObservationIgnored private let readCells = ObservedMap<String, String>()

    @ObservationIgnored private let defaults: UserDefaults?
    private static let key = "cmux.next.sidebar.priorityMarks"
    /// Where a changed mark names its session (``WorkspaceRowChanges``): the app sets its own, once.
    @ObservationIgnored public var rows: WorkspaceRowChanges

    /// `defaults` nil keeps the marks in memory only (tests).
    public init(defaults: UserDefaults?, rows: WorkspaceRowChanges) {
        (self.defaults, self.rows) = (defaults, rows)
        let saved = defaults?.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        state = saved ?? State()
        for (id, stamp) in state.read { readCells[id] = stamp }
    }

    #if DEBUG
    /// Marks that are reported to nobody (tests).
    public convenience init(defaults: UserDefaults?) { self.init(defaults: defaults, rows: WorkspaceRowChanges()) }
    #endif

    /// The one place the marks are written: `change` edits them, and each of `sessions` (the ones it can touch)
    /// whose marks are others after it gets its read cell (``readStamp(_:)``) and is named, by the lane's id (the
    /// acpmux session id a chat tab's `agentSession.session` is): the rows of the workspaces that show that chat
    /// read its marks. A change that leaves every mark as it was writes nothing, so it wakes no reader of
    /// `state`; one that leaves a session's marks as they were names nothing for it; the folds and the filter
    /// are no row's.
    private func write(_ sessions: some Sequence<String> = [String](), _ change: (inout State) -> Void) {
        let before = state
        var next = before
        change(&next)
        guard next != before else { return }
        state = next
        rows.batch {
            for id in sessions where !next.sameMarks(id, as: before) {
                readCells[id] = next.read[id]
                rows.changed(session: id)
            }
        }
        // Read marks went (a prune): the cells of chats with none go too, with the ones only read while absent.
        if next.read.count < before.read.count { readCells.compact { next.read[$0] != nil } }
    }

    /// The stamp `id` was marked read on (`state.read[id]`); observes that chat's cell only.
    public func readStamp(_ id: String) -> String? { readCells[id] }

    /// What a mark on `lane` holds for: its state and since when, or the notice it shows when the
    /// lane names one (`markKey`: another machine's chat, whose notice may have no time).
    public nonisolated static func stamp(_ lane: AgentActivityLane) -> String {
        "\(lane.state.rawValue)@\(lane.markKey ?? String(lane.since.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0))"
    }

    public func markRead(_ lane: AgentActivityLane) {
        let stamp = Self.stamp(lane)
        guard state.read[lane.id] != stamp else { return }
        write([lane.id]) { $0.read[lane.id] = stamp }
    }

    public func togglePin(_ id: String) {
        write([id]) { if $0.pinned.remove(id) == nil { $0.pinned.insert(id) } }
    }

    public func snooze(_ lane: AgentActivityLane, for duration: TimeInterval = 60 * 60, now: Date = Date()) {
        let snooze = State.Snooze(stamp: Self.stamp(lane), until: now.addingTimeInterval(duration))
        guard state.snoozed[lane.id] != snooze else { return }
        write([lane.id]) { $0.snoozed[lane.id] = snooze }
    }

    /// Hides the chat; its pin stays until acpmux stops listing it, so a refused archive keeps it.
    public func archive(_ id: String) {
        write([id]) { $0.archived.insert(id) }
    }

    /// Undoes `archive` when acpmux refused it, so the chat is not hidden here only.
    public func unarchive(_ id: String) {
        write([id]) { $0.archived.remove(id) }
    }

    public func setCollapsed(_ collapsed: Bool) { write { $0.collapsed = collapsed } }

    public func setFilter(_ filter: SidebarPriorityFilter) { write { $0.filter = filter } }

    /// Opens or folds the Archived fold.
    public func setArchivedOpen(_ open: Bool) { write { $0.archivedOpen = open } }

    /// The person dragged `id` in the Priority view, which now shows `order`: it keeps that place,
    /// and each chat dragged before keeps the place it shows at now. `moved` are other chats whose
    /// places the drag changed (the rows a filter showed, which trade the slots they held): they keep
    /// theirs too, so the ranking puts them back where the drag left them.
    public func place(_ id: String, in order: [String], moved: Set<String> = []) {
        var placed = state.placed
        for (index, other) in order.enumerated() where other == id || moved.contains(other) || placed[other] != nil {
            placed[other] = index
        }
        guard placed != state.placed else { return }
        write(placed.keys) { $0.placed = placed }
    }

    /// Drops the marks of sessions acpmux no longer lists, so the saved marks stay small.
    public func prune(keeping ids: Set<String>) {
        var next = state
        next.pinned.formIntersection(ids)
        next.archived.formIntersection(ids)
        next.read = next.read.filter { ids.contains($0.key) }
        next.snoozed = next.snoozed.filter { ids.contains($0.key) }
        next.placed = next.placed.filter { ids.contains($0.key) }
        guard next != state else { return }
        // Each session a mark of which went.
        let marked = state.pinned.union(state.archived).union(state.read.keys).union(state.snoozed.keys).union(state.placed.keys)
        write(marked.subtracting(ids)) { $0 = next }
    }

    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

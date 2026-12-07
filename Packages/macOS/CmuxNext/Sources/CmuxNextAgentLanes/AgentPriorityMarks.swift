public import CmuxNextAgentActivity
public import CmuxNextSidebar
import CmuxNextCompat
public import Foundation
public import Observation

/// The person's marks on the Priority view's chats, kept on this Mac: pinned, read, snoozed,
/// archived and dragged to a place, and whether the view is folded. A read or snooze mark holds
/// for the lane state it was made on (its `stamp`): when the chat moves on (a new question, a new
/// result) it shows again.
@Observable @MainActor
public final class AgentPriorityMarks {
    public static let shared = AgentPriorityMarks(defaults: .standard)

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
        /// The Snoozed fold is open (folded by default).
        public var snoozedOpen = false
        /// The Done fold is open (folded by default).
        public var doneOpen = false
        /// Optimistically woken sessions awaiting daemon tag clear.
        public var woken: Set<String> = []
        /// Per-chat never-settle optimistic overrides awaiting daemon confirm.
        public var neverSettle: [String: Bool] = [:]
        /// Session id to the place (0 is the top) the person dragged it to: it shows there until
        /// they drag it again, whatever its state (Leo 2026-10-21).
        public var placed: [String: Int] = [:]
        /// The filter chip picked while `sidebar.priorityView.filters` is on.
        public var filter: SidebarPriorityFilter = .all

        public nonisolated struct Snooze: Codable, Hashable, Sendable {
            public var stamp: String
            public var until: Date
            public var untilNeeded: Bool

            public init(stamp: String, until: Date, untilNeeded: Bool = false) {
                self.stamp = stamp
                self.until = until
                self.untilNeeded = untilNeeded
            }

            enum CodingKeys: String, CodingKey { case stamp, until, untilNeeded }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                stamp = try c.decode(String.self, forKey: .stamp)
                until = try c.decode(Date.self, forKey: .until)
                untilNeeded = try c.decodeIfPresent(Bool.self, forKey: .untilNeeded) ?? false
            }
        }

        public init() {}

        enum CodingKeys: String, CodingKey {
            case pinned, read, snoozed, archived, collapsed, placed, archivedOpen, snoozedOpen, doneOpen, filter
        }

        /// Each mark may be missing: marks saved by an older build still load.
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            pinned = try c.decodeIfPresent(Set<String>.self, forKey: .pinned) ?? []
            read = try c.decodeIfPresent([String: String].self, forKey: .read) ?? [:]
            snoozed = try c.decodeIfPresent([String: Snooze].self, forKey: .snoozed) ?? [:]
            archived = try c.decodeIfPresent(Set<String>.self, forKey: .archived) ?? []
            collapsed = try c.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false
            archivedOpen = try c.decodeIfPresent(Bool.self, forKey: .archivedOpen) ?? false
            snoozedOpen = try c.decodeIfPresent(Bool.self, forKey: .snoozedOpen) ?? false
            doneOpen = try c.decodeIfPresent(Bool.self, forKey: .doneOpen) ?? false
            placed = try c.decodeIfPresent([String: Int].self, forKey: .placed) ?? [:]
            // A filter a later build added reads as All here.
            filter = (try? c.decodeIfPresent(SidebarPriorityFilter.self, forKey: .filter)) ?? .all
        }

        public func isSnoozed(_ id: String, stamp: String, now: Date) -> Bool {
            if woken.contains(id) { return false }
            guard let snooze = snoozed[id] else { return false }
            guard snooze.stamp == stamp else { return false }
            return snooze.untilNeeded || now < snooze.until
        }

        /// Combined snooze check across local marks and daemon tags.
        public func isLaneSnoozed(_ lane: AgentActivityLane, now: Date) -> Bool {
            if woken.contains(lane.id) { return false }
            if isSnoozed(lane.id, stamp: AgentPriorityMarks.stamp(lane), now: now) { return true }
            return lane.isSnoozed(at: now)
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

    /// `defaults` nil keeps the marks in memory only (tests).
    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        let saved = defaults?.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        state = saved ?? State()
        for (id, stamp) in state.read { readCells[id] = stamp }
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
        state.read[lane.id] = stamp
        readCells[lane.id] = stamp
    }

    public func togglePin(_ id: String) {
        if state.pinned.remove(id) == nil { state.pinned.insert(id) }
    }

    public func snooze(_ lane: AgentActivityLane, for duration: TimeInterval = 60 * 60, now: Date = Date()) {
        state.woken.remove(lane.id)
        state.snoozed[lane.id] = State.Snooze(stamp: Self.stamp(lane), until: now.addingTimeInterval(duration))
    }

    public func snooze(_ lane: AgentActivityLane, target: SnoozeTarget) {
        state.woken.remove(lane.id)
        switch target {
        case .until(let date):
            state.snoozed[lane.id] = State.Snooze(stamp: Self.stamp(lane), until: date, untilNeeded: false)
        case .untilNeeded:
            state.snoozed[lane.id] = State.Snooze(stamp: Self.stamp(lane), until: .distantFuture, untilNeeded: true)
        }
    }

    /// Wakes a snoozed chat immediately (clearing local mark and suppressing stale daemon snooze tag until synced).
    public func wake(_ id: String) {
        state.snoozed.removeValue(forKey: id)
        state.woken.insert(id)
    }

    /// Clears a pending optimistic wake once the daemon confirmed (or refused).
    public func clearWoken(_ id: String) { state.woken.remove(id) }

    /// Records an optimistic per-chat Never Auto-Settle override (nil clears the override).
    public func setNeverSettle(_ id: String, never: Bool?) {
        state.neverSettle[id] = never
    }

    /// Opens or folds the Snoozed fold.
    public func setSnoozedOpen(_ open: Bool) { state.snoozedOpen = open }

    /// Opens or folds the Done fold.
    public func setDoneOpen(_ open: Bool) { state.doneOpen = open }

    /// Hides the chat; its pin stays until acpmux stops listing it, so a refused archive keeps it.
    public func archive(_ id: String) { if !state.archived.contains(id) { state.archived.insert(id) } }

    /// Undoes `archive` when acpmux refused it, so the chat is not hidden here only.
    public func unarchive(_ id: String) { if state.archived.contains(id) { state.archived.remove(id) } }

    public func setCollapsed(_ collapsed: Bool) { if state.collapsed != collapsed { state.collapsed = collapsed } }

    public func setFilter(_ filter: SidebarPriorityFilter) { if state.filter != filter { state.filter = filter } }

    /// Opens or folds the Archived fold.
    public func setArchivedOpen(_ open: Bool) { if state.archivedOpen != open { state.archivedOpen = open } }

    /// The person dragged `id` in the Priority view, which now shows `order`: it keeps that place,
    /// and each chat dragged before keeps the place it shows at now. `moved` are other chats whose
    /// places the drag changed (the rows a filter showed, which trade the slots they held): they keep
    /// theirs too, so the ranking puts them back where the drag left them.
    public func place(_ id: String, in order: [String], moved: Set<String> = []) {
        var placed = state.placed
        for (index, other) in order.enumerated() where other == id || moved.contains(other) || placed[other] != nil {
            placed[other] = index
        }
        if placed != state.placed { state.placed = placed }
    }

    /// Drops the marks of sessions acpmux no longer lists, so the saved marks stay small.
    public func prune(keeping ids: Set<String>) {
        var next = state
        next.pinned.formIntersection(ids)
        next.archived.formIntersection(ids)
        next.read = next.read.filter { ids.contains($0.key) }
        next.snoozed = next.snoozed.filter { ids.contains($0.key) }
        next.woken.formIntersection(ids)
        next.neverSettle = next.neverSettle.filter { ids.contains($0.key) }
        next.placed = next.placed.filter { ids.contains($0.key) }
        guard next != state else { return }
        state = next
        readCells.compact { next.read[$0] != nil }
    }

    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

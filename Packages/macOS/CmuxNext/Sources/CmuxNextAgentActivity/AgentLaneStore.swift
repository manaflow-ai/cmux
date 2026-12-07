public import CmuxNextCompat
import CmuxNextWakeups
public import Foundation
public import Observation

/// Every acpmux session's lane (cx-v9k2f): this Mac's and the acpmux peers' it mirrors, from the
/// same `_acpmux/watch` as the turn states (`AgentTurnStateFeed`). The sidebar's Priority view,
/// Chief item and session tree read it.
///
/// Reading ``lanes`` observes every session: any lane's change notifies the reader. A reader that
/// needs one session (a sidebar row, its "Now:" line) reads ``lane(_:)`` instead, which observes that
/// session alone, and a reader that needs only what links a session to its folder and pull requests
/// (and its state) reads ``links(_:)``, which a new step leaves alone. A working agent changes its lane many
/// times a second, so a whole-store read in a per-row mapping maps every row on every agent event
/// (sidebar-lag-DESIGN.md).
@Observable @MainActor
public final class AgentLaneStore {
    public static let shared = AgentLaneStore(rows: WorkspaceRowChanges())
    /// The Chief home's lanes (its subagents), apart from this Mac's own: the Priority view reads both.
    public static let chief = AgentLaneStore(rows: WorkspaceRowChanges())
    /// Where the store says which sessions' rows changed (``WorkspaceRowChanges``): the app sets its own, once.
    @ObservationIgnored public var rows: WorkspaceRowChanges

    /// Keyed by session id; empty while the watch is down. Writing it updates the per-session
    /// cells of ``lane(_:)`` and ``links(_:)`` whose value changed, and notifies readers of the whole map.
    public var lanes: [String: AgentActivityLane] {
        get {
            access(keyPath: \.lanes)
            return storage
        }
        set {
            let before = stateWatchers.isEmpty ? [:] : storage
            defer { if !stateWatchers.isEmpty { tellStates(from: before) } }
            // This write tells every whole-map reader: a pending step notice has nothing left to tell.
            if stepNoticePending {
                stepNoticePending = false
                stepNotice.cancel()
            }
            // One report for the page: each session whose lane came, went or changed, and those a changed Chief names.
            rows.batch {
                let gone = storage.keys.filter { newValue[$0] == nil }
                var changed = false
                withMutation(keyPath: \.lanes) {
                    for session in gone { changed = write(session, nil) || changed }
                    for (session, lane) in newValue { changed = write(session, lane) || changed }
                }
                if changed { revision &+= 1 }
                waiting = Set(newValue.compactMap { $0.value.state == .input ? $0.key : nil })
                if waitingSessions != waiting { waitingSessions = waiting }
                working = Set(newValue.compactMap { $0.value.state == .working ? $0.key : nil })
                if workingSessions != working { workingSessions = working }
                unread = Set(newValue.compactMap { $0.value.unread ? $0.key : nil })
                syncCells()
                syncChiefParticipants()
                syncNames()
            }
        }
    }

    /// The one place a lane is written: `session`'s lane becomes `lane` (nil: it ended). A lane that differs is
    /// stored, indexed for the rows that read it through another's key (``LaneRowIndex``), and its session's rows
    /// are named; the same lane again does nothing. Returns whether it differed.
    private func write(_ session: String, _ lane: AgentActivityLane?) -> Bool {
        let before = storage[session]
        guard before != lane else { return false }
        storage[session] = lane
        rowIndex.move(session, from: before, to: lane)
        rows.changed(session: session)
        return true
    }

    /// The sessions whose lane waits for the person (`.input`: a permission prompt or a question),
    /// kept with every write, so a reader that wants only those (Go to Next Agent Needing Input,
    /// the menu bar's count) reads a few lanes instead of ranking every one. Not observed: read
    /// it when it is used.
    @ObservationIgnored public private(set) var waiting: Set<String> = []
    /// ``waiting``, observed: written only when a session starts or stops waiting, so a reader of the waiting sessions
    /// (the Needs You tray's approvals) is not told of every agent step (main-thread-scheduling.md section 3, O7).
    public private(set) var waitingSessions: Set<String> = []
    /// The sessions whose lane runs a turn (`.working`), kept as ``waiting`` is: the menu bar's
    /// Running list reads these few lanes, never every one.
    @ObservationIgnored public private(set) var working: Set<String> = []
    /// ``working``, observed: written only when a session starts or stops a turn, as ``waitingSessions``
    /// is, so a reader of who works (the backdrop's agent glow) is not told of every agent step.
    public private(set) var workingSessions: Set<String> = []
    /// The sessions whose lane has a result nobody has seen (`unread`), kept as ``waiting`` is: the
    /// menu bar's Unread list. The person's read marks (`AgentPriorityMarks`) still apply on top.
    @ObservationIgnored public private(set) var unread: Set<String> = []

    /// Writes one session's lane (nil: it ended), as ``lanes``' setter does for that session, but
    /// in place and keeping ``waiting``, ``working`` and ``unread`` by that session alone: the
    /// watch's per-session changes, many a second while an agent works, never copy or rescan the
    /// map or the other sessions' cells.
    public func set(_ session: String, _ lane: AgentActivityLane?) {
        let ownedBefore = Self.chiefOwnership(storage[session])
        let nameBefore = storage[session]?.name
        let startBefore = storage[session]?.createdAt
        let before = storage[session]
        if before != lane { revision &+= 1 }
        if Self.sameShape(before, lane) {
            // A step of the session's output (its step, preview, activity or times): the session's cell is told now
            // (`syncCell` below) and whole-map readers at most every `stepNoticeDelay`, so many working agents no
            // longer rerun every whole-map reader on the main thread at each streamed step.
            _ = write(session, lane)
            noticeStepLater()
        } else {
            withMutation(keyPath: \.lanes) { _ = write(session, lane) }
        }
        let wasWaiting = waiting.contains(session)
        if lane?.state == .input { waiting.insert(session) } else { waiting.remove(session) }
        if waiting.contains(session) != wasWaiting { waitingSessions = waiting }
        let wasWorking = working.contains(session)
        if lane?.state == .working { working.insert(session) } else { working.remove(session) }
        if working.contains(session) != wasWorking { workingSessions = working }
        if lane?.unread == true { unread.insert(session) } else { unread.remove(session) }
        // Only this session's cell can change: the others' lanes are as they were.
        syncCell(session)
        // Rescan only when this session's Chief tags change, not on every step of its output.
        if Self.chiefOwnership(lane) != ownedBefore { syncChiefParticipants() }
        // Only a session that came, went or was renamed changes the names: a step of its output does not. Then
        // only the name it left and the name it has are looked at, never every lane (hq#22614: 2-8 s hangs in the
        // old whole-store rebuild, 214 chats and many peers' lanes on Leo's Mac).
        if lane?.name != nameBefore || lane?.createdAt != startBefore {
            let touched = nameIndex.move(session, from: nameBefore, to: lane.map { ($0.name, $0.createdAt) })
            for name in touched { syncName(name) }
        }
        if before?.state != lane?.state { for watcher in stateWatchers.values { watcher(session) } }
    }

    /// Calls `watcher` with each session whose state changed (a turn started or ended, it waits on the person, its
    /// lane came or went), inside the write, until ``removeStateWatcher(_:)``. For a reader that keeps one value per
    /// session's state (the session tree's roll-up of a workspace): it updates that one value and reads ``state(of:)``,
    /// with no observation that re-runs over every session. The watcher only updates its own value; it never writes
    /// a lane.
    public func watchStates(_ watcher: @escaping @MainActor (String) -> Void) -> UInt64 {
        stateWatcherID &+= 1
        stateWatchers[stateWatcherID] = watcher
        return stateWatcherID
    }

    public func removeStateWatcher(_ id: UInt64) { stateWatchers[id] = nil }

    /// The state of `session`'s lane now, not observed: for a ``watchStates(_:)`` watcher and for a reader that
    /// follows the states through one.
    public func state(of session: String) -> AgentActivityLane.State? { storage[session]?.state }

    @ObservationIgnored private var stateWatchers: [UInt64: @MainActor (String) -> Void] = [:]
    @ObservationIgnored private var stateWatcherID: UInt64 = 0

    /// Tells the state watchers of each session whose state differs from `before` (a whole-map write).
    private func tellStates(from before: [String: AgentActivityLane]) {
        var changed: [String] = []
        for (session, lane) in storage where before[session]?.state != lane.state { changed.append(session) }
        for session in before.keys where storage[session] == nil { changed.append(session) }
        for session in changed { for watcher in stateWatchers.values { watcher(session) } }
    }

    /// How long a whole-map reader of ``lanes`` may lag a step of a session's output (`set` with ``sameShape(_:_:)``):
    /// at most four whole-map notices a second, however many agents stream. A session's own cell (``lane(_:)``) is
    /// told at once. Leo's Mac drew seconds-late keystrokes with most busy main-thread samples in Observation reruns of
    /// whole-map readers (Chief status, machines sidebar, Dock menu, Priority view), one per streamed step of every
    /// working agent (Leo, 2026-11-30: "i have multi second delays on inputs").
    public static let stepNoticeDelay: Duration = .milliseconds(250)
    @ObservationIgnored private var stepNoticePending = false
    /// The pending notice's deadline: a one-shot timer that a whole-map write or an early ``noticeSteps()`` takes back,
    /// so no sleeping task wakes the process for a notice already given (plans/cmux-next/idle-wakeups.md).
    @ObservationIgnored private let stepNotice = DemandTimer(owner: "agent-lanes.step-notice")

    /// Tells whole-map readers of ``lanes`` once, ``stepNoticeDelay`` after the first step not yet told.
    private func noticeStepLater() {
        guard !stepNoticePending else { return }
        stepNoticePending = true
        stepNotice.schedule(after: Self.stepNoticeDelay, reason: "step-notice") { @MainActor [weak self] in self?.noticeSteps() }
    }

    /// Tells whole-map readers of ``lanes`` of the steps written since the last notice, now. Tests call it to skip the delay.
    public func noticeSteps() {
        guard stepNoticePending else { return }
        stepNoticePending = false
        stepNotice.cancel()
        withMutation(keyPath: \.lanes) {}
    }

    /// Whether `new` differs from `old` only in what a step of the session's output changes: both are lanes, and
    /// what a whole-map reader groups, counts or ranks by (presence, state, unread, name, owner, links) is the same.
    static func sameShape(_ old: AgentActivityLane?, _ new: AgentActivityLane?) -> Bool {
        guard let old, let new else { return false }
        return old.id == new.id && old.name == new.name && old.title == new.title && old.peer == new.peer
            && old.workspaceID == new.workspaceID && old.parent == new.parent
            && old.chiefChildren == new.chiefChildren && old.chiefParticipant == new.chiefParticipant
            && old.state == new.state && old.error == new.error && old.harness == new.harness
            && old.unread == new.unread && old.project == new.project && old.spawnedBy == new.spawnedBy
            && old.sidebarRequiresOpen == new.sidebarRequiresOpen && old.cwd == new.cwd
            && old.pullRequests == new.pullRequests && old.chat == new.chat && old.createdAt == new.createdAt
            && old.markKey == new.markKey && old.agentSession == new.agentSession
    }

    /// ``names`` and ``sessionStarts`` from the whole store (a whole-store write): O(lanes).
    private func syncNames() {
        nameIndex = LaneNameIndex(storage)
        let current = nameIndex.names
        if names != current { names = current }
        let starts = nameIndex.starts
        if sessionStarts != starts { sessionStarts = starts }
    }

    /// ``names`` and ``sessionStarts`` for `name` alone, from the index: O(sessions of that name). Each is written
    /// only when it changed, so its readers are told only when a name comes, goes or its start moves.
    private func syncName(_ name: String) {
        let present = nameIndex.has(name)
        if names.contains(name) != present {
            if present { names.insert(name) } else { names.remove(name) }
        }
        let start = nameIndex.start(of: name)
        if sessionStarts[name] != start { sessionStarts[name] = start }
    }
    /// Which sessions have each lane name, and their starts: what ``names`` and ``sessionStarts`` are made of, kept
    /// per session so a session's write updates its names without a pass over every lane.
    @ObservationIgnored private var nameIndex = LaneNameIndex()

    /// A lane's Chief ownership pair (its `mux.children` key and participant), on this Mac only.
    private static func chiefOwnership(_ lane: AgentActivityLane?) -> [String]? {
        guard let lane, lane.peer == nil, let key = lane.chiefChildren, let chief = lane.chiefParticipant else { return nil }
        return [key, chief]
    }

    private func syncChiefParticipants() {
        let identities = Dictionary(storage.values.compactMap { lane -> (String, String)? in
            Self.chiefOwnership(lane).map { ($0[0], $0[1]) }
        }, uniquingKeysWith: { first, _ in first })
        guard chiefParticipants != identities else { return }
        let before = chiefParticipants
        chiefParticipants = identities
        // Only the rows that read a changed entry: a chat of this Mac whose `parent` is that entry's key.
        rows.batch {
            for key in Set(before.keys).union(identities.keys) where before[key] != identities[key] {
                for session in rowIndex.children(of: key) { rows.changed(session: session) }
            }
        }
    }
    @ObservationIgnored private var storage: [String: AgentActivityLane] = [:]
    /// Which sessions' rows read a Chief's entry or a pull request's answer, kept by ``write(_:_:)``.
    @ObservationIgnored private var rowIndex = LaneRowIndex()
    /// Counts the writes that changed a lane (``set(_:_:)``, ``lanes``' setter), observed: a reader that only needs to
    /// know that some lane changed (`agent_chat.changed`, AppProviderChangeFeed.agentChats) reads this one number
    /// instead of every lane. Reading ``lanes`` there mapped and compared every lane on the main thread at each agent
    /// step (a 2.0 s hang in NIGHTLY 23c9f5a, 2026-11-11 01:11:27Z, `agentChats` under the feed's observation).
    public private(set) var revision: UInt64 = 0
    /// One observable cell per session a reader asked for (``lane(_:)``, ``links(_:)``).
    @ObservationIgnored private var cells: [String: AgentLaneCell] = [:]
    /// The acpmux socket whose watch fills the store (set by `AgentTurnStateFeed`), for requests
    /// about its sessions such as the Priority view's Archive.
    @ObservationIgnored public var socketPath: String?
    /// The watch is up and has delivered its page: `lanes` is every session, not a gap.
    public var live = false {
        didSet {
            guard oldValue != live else { return }
            // Going down, keep the sessions it showed (before `lanes` is emptied), for the gap; a page ends the gap.
            guard live else { return beforeGap = Set(storage.keys) }
            let gap = beforeGap
            if gap != nil { beforeGap = nil }
            wentLive(after: gap, listing: storage.keys)
        }
    }

    /// The sessions the watch listed when it last went down, nil while it is live or before its first page. Through a
    /// watch gap the sidebar keeps these sessions' rows and leaves the ones it had hidden (gone sessions) hidden
    /// (`keepsWorkspace`; Leo 2026-11-05: "randomly there's these workspaces that appear and disappear").
    public private(set) var beforeGap: Set<String>?

    /// Changes only when ownership changes; ordinary lane output does not remap every row.
    public private(set) var chiefParticipants: [String: String] = [:]

    /// The names of the sessions that have a lane (acpmux's session names, such as the Chief's
    /// `optchat-sub-<home>-a<n>` subagents). Changes only when a session comes, goes or is renamed, so a
    /// reader that needs which sessions exist (Home's queued agents that start) is not told of every step.
    public private(set) var names: Set<String> = []
    /// When each named session began (its lane's `createdAt`), by session name; a session whose start is not known
    /// is left out. Changes only when a session comes, goes, is renamed or learns its start, as ``names`` does, so
    /// Home's agent pills count from a session's start without being told of every step.
    public private(set) var sessionStarts: [String: Date] = [:]

    /// `rows`: where the store says which sessions' rows changed.
    public init(rows: WorkspaceRowChanges) { self.rows = rows }

    #if DEBUG
    /// A store that reports to nobody (tests).
    public convenience init() { self.init(rows: WorkspaceRowChanges()) }
    #endif

    /// The lane of `session`, observing that session only: another session's change does not
    /// notify the reader.
    public func lane(_ session: String) -> AgentActivityLane? { cell(session).lane }

    /// Whether the watch currently has a lane for `session`, observing only presence changes.
    /// A lane's state may change many times per second; structural sidebar readers must not
    /// rebuild when that happens.
    public func sessionIsLive(_ session: String) -> Bool { cell(session).hasLiveSession }

    /// What links `session` to its folder, its pull requests and the chat that started it, and its
    /// state, observing only that: a new step of the session does not notify the reader.
    public func links(_ session: String) -> AgentLaneLinks? { cell(session).links }

    /// ``links(_:)`` without the state (it reads `.idle` always), observing only that: a turn that starts or ends does
    /// not notify the reader. With ``watchStates(_:)`` for the states, a reader of every session's links re-runs only
    /// when a session's folder, pull requests or parent change.
    public func ties(_ session: String) -> AgentLaneLinks? { cell(session).ties }

    /// The chat key for `session`, observing only the chat binding. A turn-state update leaves
    /// this value alone, so chat-history projections do not re-scan every tab while an agent works.
    public func chat(_ session: String) -> String? { cell(session).chat }

    /// This Mac's sessions whose lane asks for the pull request of one of `keys` (its folder, or a pull request URL
    /// it opened), read without observing any lane and without a pass over the lanes (``LaneRowIndex``).
    public func sessions(asking keys: some Sequence<String>) -> Set<String> {
        keys.reduce(into: Set<String>()) { $0.formUnion(rowIndex.sessions(asking: $1)) }
    }

    /// The pull request answers of `keys` (folders, pull request URLs) changed: the rows of the sessions asking for
    /// one read it through their lane (the Red CI of their chip), so the store that knows who asks names them.
    public func rowsChanged(asking keys: some Sequence<String>) {
        rows.batch { for session in sessions(asking: keys) { rows.changed(session: session) } }
    }

    private func cell(_ session: String) -> AgentLaneCell {
        if let cell = cells[session] { return cell }
        let cell = AgentLaneCell(storage[session])
        cells[session] = cell
        return cell
    }

    /// Writes each cell whose session's lane changed; drops cells of ended sessions once they are
    /// told (their readers re-read and get a fresh cell).
    private func syncCells() {
        guard !cells.isEmpty else { return }
        var ended: [String] = []
        for (session, cell) in cells {
            let lane = storage[session]
            let wasLive = cell.hasLiveSession
            cell.update(lane)
            if wasLive, lane == nil { ended.append(session) }
        }
        for session in ended { cells[session] = nil }
    }

    /// ``syncCells()`` for one session, when only its lane changed.
    private func syncCell(_ session: String) {
        guard let cell = cells[session] else { return }
        let lane = storage[session]
        let wasLive = cell.hasLiveSession
        cell.update(lane)
        if wasLive, lane == nil { cells[session] = nil }
    }
}

/// Lane names to the sessions that have them (and each session's start), for ``AgentLaneStore``'s ``names`` and
/// ``sessionStarts``: moving one session costs the sessions sharing its old and new names, never every lane.
struct LaneNameIndex {
    private var sessions: [String: [String: Date?]] = [:]

    init() {}

    init(_ lanes: [String: AgentActivityLane]) {
        for (session, lane) in lanes { sessions[lane.name, default: [:]][session] = .some(lane.createdAt) }
    }

    var names: Set<String> { Set(sessions.keys) }

    /// The newest start of each name that has one (as `Dictionary(uniquingKeysWith: max)` made it).
    var starts: [String: Date] {
        var starts: [String: Date] = [:]
        for name in sessions.keys { if let start = start(of: name) { starts[name] = start } }
        return starts
    }

    func has(_ name: String) -> Bool { sessions[name] != nil }

    /// The newest start among `name`'s sessions; nil when none knows its start.
    func start(of name: String) -> Date? {
        sessions[name]?.values.compactMap { $0 }.max()
    }

    /// Moves `session` from the name it had (`old`, nil: it had no lane) to `new` (nil: its lane ended); returns the
    /// names whose sessions changed.
    mutating func move(_ session: String, from old: String?, to new: (name: String, start: Date?)?) -> [String] {
        if let old {
            sessions[old]?[session] = nil
            if sessions[old]?.isEmpty == true { sessions[old] = nil }
        }
        if let new { sessions[new.name, default: [:]][session] = .some(new.start) }
        return [old, new?.name].compactMap { $0 }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}

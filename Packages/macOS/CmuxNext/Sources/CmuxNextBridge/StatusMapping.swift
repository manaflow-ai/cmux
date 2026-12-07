public import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextDesign
public import CmuxNextTabs
import Foundation

/// Turns the status facts the daemon publishes about a tab into
/// `StatusReport`s, and merges them per tab and per workspace with
/// `StatusStack` (plans/cmux-next/status-indicators.md). The app only
/// renders: every fact here is written by its owner (agent hooks through
/// the session host; running shell commands from the terminal record's
/// `extra.busy`; `workspace_status` entries and OSC 9;4 terminal progress
/// once the app reads them).
public struct StatusMapping {
    /// The app's mapping: made before the app is, so the app sets ``rows`` once.
    public static let shared = Self(rows: WorkspaceRowChanges())

    /// The local acpmux turn states (agent chat tabs).
    let turns: AgentTurnStateStore
    /// This client's seen OSC 7501 `done` and `error` records.
    let seen: ProgramStatusSeenStore
    /// Shared workspace-row seen state for every mapped status source.
    let statusSeen: SidebarStatusSeenStore

    /// `rows`: where a look at a workspace's status says whose sidebar row changed (the mapping's own
    /// ``SidebarStatusSeenStore`` reports there).
    public init(turns: AgentTurnStateStore = .shared, seen: ProgramStatusSeenStore = .shared, rows: WorkspaceRowChanges) {
        self.init(turns: turns, seen: seen, statusSeen: SidebarStatusSeenStore(rows: rows))
    }

    /// A mapping over a seen store the caller made (with its own ``SidebarStatusSeenStore/rows``).
    public init(turns: AgentTurnStateStore = .shared, seen: ProgramStatusSeenStore = .shared, statusSeen: SidebarStatusSeenStore) {
        self.turns = turns
        self.seen = seen
        self.statusSeen = statusSeen
    }

    #if DEBUG
    /// A mapping whose row changes nobody hears (tests).
    public init(turns: AgentTurnStateStore = .shared, seen: ProgramStatusSeenStore = .shared) {
        self.init(turns: turns, seen: seen, rows: WorkspaceRowChanges())
    }
    #endif

    /// Where this mapping's looks say whose sidebar row changed. The app sets it once on ``shared``.
    public var rows: WorkspaceRowChanges {
        get { statusSeen.rows }
        nonmutating set { statusSeen.rows = newValue }
    }

    /// Marks every source that contributes a workspace row as seen.
    @discardableResult
    public func markSeen(tabs: [TabModel], status: WorkspaceStatus?, workspaceID: String) -> Bool {
        statusSeen.markSeen(tabs.flatMap(reports) + reports(status), workspaceID: workspaceID)
    }

    /// A look at `tab` (focus, a click, opening it; typing and the timeout do not call this) sees its
    /// workspace row's symbols, as it reads the row's blue dot. O(1) lookup by the
    /// store's indexes; client view state, the daemon keeps the reports.
    @discardableResult
    public func markSeen(workspaceOf tab: TabModel, in store: DaemonStore) -> Bool {
        guard let pane = store.pane(holding: tab), let workspace = store.workspace(containing: pane.handle) else { return false }
        return markSeen(tabs: workspace.screens.flatMap(\.panes).flatMap(\.tabs), status: workspace.status, workspaceID: workspace.id)
    }

    /// The reports one tab contributes.
    public func reports(_ tab: TabModel) -> [StatusReport] {
        var reports: [StatusReport] = []
        if let agent = tab.agent, let state = state(agent.state), !yieldsToProgram(agent, tab.programStatus) {
            reports.append(StatusReport(id: "agent:\(tab.id)", source: .agent, state: state,
                                        label: agent.agent, updatedAtMs: agent.updatedAtMs))
        }
        if let record = ProgramStatusRecord.strongest(current(seen.visible(tab), agent: tab.agent)), let state = state(record) {
            // The title only: `app` is a machine name, never the only label.
            reports.append(StatusReport(id: "program:\(tab.id)", source: .program, state: state, label: record.title))
        }
        // A finished turn is no row symbol of its own (cmux#66105): the chat's daemon notification
        // says it, as the tab's blue dot and its pane's ring, and reading that is what clears the
        // row. acpmux's `done` alone drew a blue dot with no ring to dismiss, went when the person
        // entered the workspace before the tab's dot did, and stayed while the next turn ran.
        if let ref = tab.agentSession, let turn = visibleTurn(tab), turn != .done {
            reports.append(StatusReport(id: "acp:\(ref.session ?? tab.id)", source: .agent, state: state(turn), label: ref.harness))
        }
        if let report = command(tab) { reports.append(report) }
        return reports
    }

    /// A plain shell command (the daemon's `extra.busy`) that has run `status.inferCommandBusyAfter`:
    /// busy, the weakest source. A younger one arms the tab's one-shot recheck for when it comes of age.
    /// An agent's terminal shows its own hook or turn state instead: the agent CLI is one long command
    /// that would look busy while it waits at its prompt.
    func command(_ tab: TabModel, nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) -> StatusReport? {
        let behavior = DesignSettings.shared.statusBehavior
        guard behavior.inferCommandBusy, tab.agent == nil, tab.agentSession == nil, var since = tab.commandSinceMs else { return nil }
        _ = tab.commandRecheck
        // A daemon whose clock runs ahead (another machine) counts from when this client saw the command.
        if let seen = tab.commandSeenAt { since = min(since, UInt64(seen.timeIntervalSince1970 * 1000)) }
        let age = nowMs > since ? nowMs - since : 0
        let after = UInt64(behavior.inferCommandBusyAfter * 1000)
        guard age >= after else {
            tab.recheckCommand(after: .milliseconds(after - age))
            return nil
        }
        return StatusReport(id: "command:\(tab.id)", source: .command, state: .busy(progress: nil), updatedAtMs: since)
    }

    /// Roster sources that infer state from the screen (the agent plugin,
    /// legacy `detected`), unlike a hook or an OSC 7501 report the program
    /// sends itself.
    static let detectorSources: Set<String> = ["plugin", "detected"]

    /// The roster report and the terminal's OSC 7501 records are two reports of one agent, and the
    /// newer one is its state, so a stale `working` in either source shows no spinner.
    ///
    /// A roster report gives way to a record reported later: a hook roster that never saw its
    /// turn end (a missed Stop, a restart) yields to the program's own later `done` or `idle`. A
    /// detector's report also yields to a record of the same time: an explicit report is never
    /// hidden by a guess. A record without a report time (an older host) counts as fresher.
    func yieldsToProgram(_ agent: AgentStatus, _ records: [ProgramStatusRecord]) -> Bool {
        let detector = agent.source.map(Self.detectorSources.contains) ?? false
        return records.contains { record in
            let at = record.updatedAtMs ?? .max
            return detector ? at >= agent.updatedAtMs : at > agent.updatedAtMs
        }
    }

    /// The OSC 7501 records still current against the terminal's hook roster: a `working` or
    /// `blocked` record reported before the agent's latest hook is stale. Codex keeps reporting
    /// `working` after its turn ends while a background terminal runs, and its Stop hook (idle)
    /// is the newer fact (user, Oct 30). A `done` or `error` record stays: it is an unseen outcome
    /// for the tab's badge, not a state. A detector's guess outranks no record.
    func current(_ records: [ProgramStatusRecord], agent: AgentStatus?) -> [ProgramStatusRecord] {
        guard let agent, !records.isEmpty, !(agent.source.map(Self.detectorSources.contains) ?? false) else { return records }
        return records.filter { record in
            guard record.state == .working || record.state == .blocked, let at = record.updatedAtMs else { return true }
            return at >= agent.updatedAtMs
        }
    }

    /// The turn state still to show. acpmux owns what the person has seen of
    /// a chat (cx-n8ou): a completed turn is `done` only while it is unread.
    public func visibleTurn(_ tab: TabModel) -> AgentTurnState? {
        turn(tab)
    }

    /// The acpmux turn state of an agent chat tab, nil for every other tab.
    public func turn(_ tab: TabModel) -> AgentTurnState? {
        tab.agentSession.flatMap(turns.state(for:))
    }

    /// An acpmux turn or an OSC 7501 program waits for the user (the tab's
    /// still attention badge).
    public func needsInput(_ tab: TabModel) -> Bool {
        turn(tab) == .needsInput || ProgramStatusRecord.strongest(current(tab.programStatus, agent: tab.agent))?.state == .blocked
    }

    /// What the tab's strongest blocked OSC 7501 record waits for
    /// (permission, question, auth), for the tab's needs-input badge; nil
    /// when nothing blocks or the program named no kind.
    public func blockedKind(_ tab: TabModel) -> StatusBlockedKind? {
        guard let record = ProgramStatusRecord.strongest(current(tab.programStatus, agent: tab.agent)), record.state == .blocked else { return nil }
        return record.kind.flatMap { StatusBlockedKind(rawValue: $0.rawValue) }
    }

    /// An unseen OSC 7501 outcome for the tab's badge: `error` is a failure,
    /// `done` a success, until the user looks at the terminal. Nil while a
    /// stronger record (blocked, working) is live or nothing is unseen.
    /// An agent chat's failed or lost turn is the same failure (acpmux owns
    /// it); its completed turn shows as its notification's dot (cmux#66105).
    public func outcome(_ tab: TabModel) -> TabStatus? {
        switch ProgramStatusRecord.strongest(seen.visible(tab))?.state {
        case .error?: return .failure
        case .done?: return .success
        default: break
        }
        // A chat's finished turn is its notification's blue dot, never a badge of its own (cmux#66105).
        switch visibleTurn(tab) {
        case .failed?, .lost?: return .failure
        default: return nil
        }
    }

    /// The shown OSC 7501 record's title and message for a hover detail (cx-6so.36.9): program
    /// text, untrusted, folded to one plain line after the program's `app` name, so it says
    /// whose words they are; nil when it has neither or nothing shows.
    public func detail(_ tab: TabModel) -> String? {
        guard let record = ProgramStatusRecord.strongest(seen.visible(tab)) else { return nil }
        let parts = [record.title, record.msg].compactMap { $0?.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return (record.app.map { "\($0): " } ?? "") + parts.joined(separator: " · ")
    }

    /// One tab's merged status.
    public func summary(_ tab: TabModel) -> StatusSummary {
        StatusStack.resolve(reports(tab), honoring: honored)
    }

    /// The strongest loading or working report of one tab, for the tab's
    /// icon slot: a waiting or failed source does not hide another source's
    /// mark there, because the tab's badge already marks those states.
    /// Agent work leaves the slot when `showAgentWorkingOnTabs` is off.
    public func loading(_ tab: TabModel) -> StatusSummary {
        let showsWorking = DesignSettings.shared.statusIndicator.showsAgentWorkingOnTabs
        return StatusStack.resolve(reports(tab).filter { $0.state.isLoading || ($0.state.isWorking && showsWorking) },
                                   honoring: honored)
    }

    /// Some tab of a workspace has agent work (an acpmux turn, a hook or an
    /// OSC 7501 `working` record), even while a stronger state (waiting)
    /// wins the row's merged status: the row's working slot
    /// (`WorkspaceRowContent.showsWorking`).
    public func isWorking(tabs: [TabModel]) -> Bool {
        tabs.contains { tab in reports(tab).contains { $0.state.isWorking } }
    }

    /// A workspace's merged status over its tabs and its `cmux status set` entries.
    public func summary(tabs: [TabModel], status: WorkspaceStatus? = nil, workspaceID: String? = nil) -> StatusSummary {
        let superseded = supersededFailures(tabs)
        let reports = tabs.flatMap(reports).filter { !superseded.contains($0.id) } + reports(status)
        return StatusStack.resolve(statusSeen.visible(reports, workspaceID: workspaceID ?? status?.workspaceID.rawValue), honoring: honored)
    }

    /// The report ids (`acp:<session>`) of each failed or lost agent chat that another chat of the same
    /// workspace went on past (cmux#48434: "just because one of them is red and open but something else is
    /// running means that this shouldnt be red again"): one that works or waits on the person now, or one
    /// that came to rest after the failure (acpmux's `lane.since`), the chat continued or forked and
    /// finished. The workspace's merged mark leaves them out; the failed chat's own tab keeps its mark. A
    /// failure with nothing after it, or beside only other failures, stays.
    func supersededFailures(_ tabs: [TabModel]) -> Set<String> {
        struct Chat { let id: String; let state: AgentTurnState?; let since: UInt64? }
        var chats: [String: Chat] = [:]
        for tab in tabs {
            guard let ref = tab.agentSession else { continue }
            let id = ref.session ?? tab.id
            let detail = turns.detail(for: ref)
            chats[id] = Chat(id: id, state: turn(tab), since: detail?.laneSinceMs)
        }
        let failed = chats.values.filter { $0.state == .failed || $0.state == .lost }
        guard !failed.isEmpty, failed.count < chats.count else { return [] }
        let others = chats.values.filter { $0.state != .failed && $0.state != .lost }
        let active = others.contains { $0.state == .working || $0.state == .needsInput }
        let lastRest = others.filter { $0.state == .done || $0.state == nil }.compactMap(\.since).max()
        return Set(failed.filter { chat in
            if active { return true }
            guard let lastRest, let since = chat.since else { return false }
            return lastRest > since
        }.map { "acp:\($0.id)" })
    }

    /// A workspace's merged status, each tab's own (a hover card tab row's mark) and whether any tab has
    /// agent work, from one read of each tab's reports: ``summary(tabs:status:)``, ``summary(_:)``
    /// per tab and ``isWorking(tabs:)`` at once (u9696, Lawrence's scratch/a-hover-tabs).
    public func summaries(tabs: [TabModel], status: WorkspaceStatus? = nil, workspaceID: String? = nil)
        -> (workspace: StatusSummary, tabs: [StatusIndicatorState], working: Bool) {
        let honored = honored
        let superseded = supersededFailures(tabs)
        var all: [StatusReport] = []
        var states: [StatusIndicatorState] = []
        states.reserveCapacity(tabs.count)
        var working = false
        let seenWorkspace = workspaceID ?? status?.workspaceID.rawValue
        for tab in tabs {
            let own = reports(tab)
            let visible = statusSeen.visible(own, workspaceID: seenWorkspace)
            if visible.isEmpty {
                states.append(.idle)
                continue
            }
            states.append(StatusStack.resolve(visible, honoring: honored).state)
            working = working || visible.contains { $0.state.isWorking }
            all += visible.filter { !superseded.contains($0.id) }
        }
        let workspaceReports = statusSeen.visible(all + reports(status), workspaceID: seenWorkspace)
        return (StatusStack.resolve(workspaceReports, honoring: honored), states, working)
    }

    /// The reports of a workspace's status entries that carry a state (`cmux status set --state`,
    /// `status run`; cx-lko8w): busy with its progress, waiting, error, success. `info` and plain
    /// lines draw only their text. The daemon clears owned entries (TTL, owner exit).
    public func reports(_ status: WorkspaceStatus?) -> [StatusReport] {
        (status?.entries ?? []).compactMap { entry in
            let state: StatusIndicatorState? = switch entry.state {
            case "busy": .busy(progress: entry.progress.map { min(max($0, 0), 1) })
            case "waiting": .waiting
            case "error": .error
            case "success": .success
            default: nil
            }
            guard let state else { return nil }
            return StatusReport(id: "status:\(entry.key)", source: .explicit, state: state, label: entry.text,
                                style: entry.style.flatMap(StatusIndicatorStyle.init(rawValue:)))
        }
    }

    /// Sources whose style hint wins (`appearance.statusIndicator.honorStatusStyle`).
    var honored: Set<StatusReport.Source> { DesignSettings.shared.statusIndicator.honoredStyleSources }

    /// Agent hook state as an indicator state. `done` is not shown here:
    /// the tab's status badge marks it, and a finished agent is not loading.
    func state(_ agent: AgentState) -> StatusIndicatorState? {
        switch agent {
        case .working: .working
        case .blocked: .waiting
        case .idle, .done, .unknown: nil
        }
    }

    /// An OSC 7501 record as an indicator state. `reports` passes only
    /// records still to show, so a `done` or `error` here is unseen.
    func state(_ record: ProgramStatusRecord) -> StatusIndicatorState? {
        switch record.state {
        case .working: .working(progress: record.progress.map { Double($0) / 100 })
        case .blocked: .waiting(kind: record.kind.flatMap { StatusBlockedKind(rawValue: $0.rawValue) })
        case .error: .error
        case .done: .success
        case .idle: nil
        }
    }

    /// An acpmux turn state as an indicator state.
    func state(_ turn: AgentTurnState) -> StatusIndicatorState {
        switch turn {
        case .working: .working
        case .needsInput: .waiting
        case .failed, .lost: .error
        case .done: .success
        }
    }
}

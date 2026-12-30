import CmuxNextAgentActivity
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextPageContract
import Foundation

/// The Chief view gallery's `agents_changed` stream (``ChiefViewsPageProvider``): every agent row, kept from the change
/// of one lane or one workspace, never from a pass over the session.
///
/// It used to read ``ChiefViewsAgent/current(lanes:workspaces:machineName:)`` inside one observation: the whole lane
/// map and every tab of every workspace (its agent, title, folder and branch), so one agent's hook report, one title or
/// one lane's change mapped, compared and sent every row of a session of 1,451 workspaces again while a page was open.
///
/// Now each part has its own observation:
/// - each workspace's terminal agents (``ObservedItemsFeed``): a tab's change re-maps its workspace only and replaces
///   that workspace's rows;
/// - each lane (``AgentLaneStore/lane(_:)``, that session's cell): a lane's change re-maps that lane only. Which
///   sessions have a lane is read from the store's keys, and acted on only when a session comes or goes.
///
/// Each row's JSON is made when its row changes and kept; a change hands the page the kept rows (what it shows).
@MainActor
final class ChiefViewsAgentsFeed {
    typealias JSON = CmuxNextPageContract.JSONValue

    /// One workspace's terminal agents, in tab order.
    nonisolated struct WorkspaceAgents: Equatable, Sendable {
        var rows: [ChiefViewsAgent]
    }

    /// One lane's session, as an object: ``ObservedItems`` keeps one observation per model object. One object per
    /// session while it has a lane (``sessions``), so a list change restarts no lane's observation.
    nonisolated final class Session: Sendable {
        let id: String
        init(_ id: String) { self.id = id }
    }

    private let lanes: AgentLaneStore
    private let workspaces: @MainActor () -> [(WorkspaceModel, ChiefViewsHost.Machine)]
    private var changed: (@MainActor (JSON) -> Void)?

    /// Each listed workspace's machine, by the workspace's object, as of the last list.
    private var machines: [ObjectIdentifier: ChiefViewsHost.Machine] = [:]
    private var terminals: ObservedItemsFeed<WorkspaceModel, WorkspaceAgents>?
    /// The JSON rows of each workspace that has a terminal agent, by its place in the workspace list.
    private var terminalRows: [Int: [JSON]] = [:]

    private var sessions: [String: Session] = [:]
    private var laneItems: ObservedItems<Session, ChiefViewsAgent>?
    private var laneList: Task<Void, Never>?
    /// The lanes' JSON rows, in session order (the places of ``ObservedItems/Change``).
    private var laneRows: [JSON] = []

    /// Both parts have their first rows: from then on each change is an event.
    private var listedLanes = false
    private var listedWorkspaces = false

    private let tabTitle: @MainActor (TabModel, String) -> String

    init(lanes: AgentLaneStore, workspaces: @escaping @MainActor () -> [(WorkspaceModel, ChiefViewsHost.Machine)],
         tabTitle: @escaping @MainActor (TabModel, String) -> String = ChiefViewsAgent.defaultTabTitle) {
        self.lanes = lanes
        self.workspaces = workspaces
        self.tabTitle = tabTitle
    }

    /// Starts following the agents (once). `changed` gets every row after each change; the first rows are not sent
    /// (the page reads them with `agents`).
    func start(changed: @escaping @MainActor (JSON) -> Void) {
        guard self.changed == nil else { return }
        self.changed = changed
        let lanes = lanes
        laneItems = ObservedItems(item: { session in lanes.lane(session.id).map(ChiefViewsAgent.init(lane:)) },
                                  same: { $0 == $1 }, changedItem: { [weak self] change in self?.laneChanged(change) })
        // task-owner: the page's subscription (``stop()``); event-driven (Observation). The keys are a set, so a lane's
        // own change (its step, its state) emits nothing here: its cell above has it.
        laneList = Task { [weak self] in
            for await keys in ObservationStream({ () -> Set<String> in
                let map = lanes.lanes
                // The store has no observed list of its sessions apart from the whole map: its keys are visited at
                // each change of a lane's shape (state, title) and at its step notices, nothing more is mapped.
                ObservationWork.visited(map.count, "ChiefViewsAgentsFeed.laneKeys")
                return Set(map.keys)
            }) {
                guard let self else { return }
                lanesListed(keys)
            }
        }
        let terminals = ObservedItemsFeed<WorkspaceModel, WorkspaceAgents>(
            list: { [weak self] in self?.listWorkspaces() },
            // By object: a workspace the store replaced is a new model.
            id: { "\(ObjectIdentifier($0))" },
            item: { [weak self] workspace in self?.agents(in: workspace) },
            update: { [weak self] update in self?.workspacesChanged(update) })
        self.terminals = terminals
        terminals.start()
    }

    /// Stops following; nothing more is sent.
    func stop() {
        changed = nil
        laneList?.cancel()
        laneList = nil
        laneItems?.cancelAll()
        laneItems = nil
        terminals?.stop()
        terminals = nil
    }

    // MARK: Workspaces

    /// The workspaces in order, keeping each one's machine for its rows. Read in the list's observation: it observes
    /// which workspaces there are, never their tabs.
    private func listWorkspaces() -> [WorkspaceModel] {
        let listed = workspaces()
        machines = Dictionary(listed.map { (ObjectIdentifier($0.0), $0.1) }, uniquingKeysWith: { first, _ in first })
        return listed.map(\.0)
    }

    /// One workspace's terminals with a live hook agent, in tab order. A chat tab is an acpmux session, so its lane
    /// already has a row.
    private func agents(in workspace: WorkspaceModel) -> WorkspaceAgents {
        guard let machine = machines[ObjectIdentifier(workspace)] else { return WorkspaceAgents(rows: []) }
        return WorkspaceAgents(rows: ChiefViewsAgent.terminals(in: workspace, machine: machine, tabTitle: tabTitle))
    }

    private func workspacesChanged(_ update: ObservedItemsFeed<WorkspaceModel, WorkspaceAgents>.Update) {
        switch update {
        case .items(let items):
            // A workspace came or went (or the first read): every workspace's rows, from the feed's kept items.
            ObservationWork.visited(items.count, "ChiefViewsAgentsFeed.workspaces")
            terminalRows = [:]
            for (place, item) in items.enumerated() where !item.rows.isEmpty {
                terminalRows[place] = item.rows.map(ChiefViewsPageProvider.json)
            }
            let first = !listedWorkspaces
            listedWorkspaces = true
            if !first { send() }
        case .item(let change):
            // One workspace's rows changed: only its JSON is made again.
            ObservationWork.visited(1, "ChiefViewsAgentsFeed.workspace")
            terminalRows[change.position] = change.new.rows.isEmpty ? nil : change.new.rows.map(ChiefViewsPageProvider.json)
            send()
        }
    }

    // MARK: Lanes

    /// The sessions with a lane changed (one came or went, or the first read): each session's row from its own
    /// observation, which a session new here starts.
    private func lanesListed(_ keys: Set<String>) {
        guard let laneItems else { return }
        let ordered = keys.sorted()
        var next: [String: Session] = [:]
        for key in ordered { next[key] = sessions[key] ?? Session(key) }
        sessions = next
        let items = laneItems.items(for: ordered.compactMap { next[$0] }, id: { $0.id })
        ObservationWork.visited(items.count, "ChiefViewsAgentsFeed.lanes")
        laneRows = items.map(ChiefViewsPageProvider.json)
        let first = !listedLanes
        listedLanes = true
        if !first { send() }
    }

    /// One lane changed: only its row is made again.
    private func laneChanged(_ change: ObservedItems<Session, ChiefViewsAgent>.Change) {
        guard laneRows.indices.contains(change.position) else { return }
        ObservationWork.visited(1, "ChiefViewsAgentsFeed.lane")
        laneRows[change.position] = ChiefViewsPageProvider.json(change.new)
        send()
    }

    // MARK: Reply

    /// Hands the page every row: the lanes, then each workspace's terminals in workspace order. Only workspaces that
    /// have a terminal agent are visited.
    private func send() {
        guard listedLanes, listedWorkspaces, let changed else { return }
        ObservationWork.visited(terminalRows.count, "ChiefViewsAgentsFeed.reply")
        var rows = laneRows
        for place in terminalRows.keys.sorted() { rows += terminalRows[place] ?? [] }
        changed(.object(["agents": .array(rows)]))
    }
}

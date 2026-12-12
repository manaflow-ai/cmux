import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import Observation

/// The terminal agents the backdrop's glow answers (``ChiefViewsHost/followingAgentGlow(localMachine:_:theme:)``): which
/// machines have a terminal agent that works or waits on the person, kept from one workspace's change at a time.
///
/// The glow used to walk every tab of every workspace (``BackdropAgentGlow/Agent/current(workspaces:machineName:localMachine:lanes:)``)
/// at each agent that started or stopped working: with 250 working agents in a session of 1,451 workspaces, a pass
/// over the session several times a second. Now each workspace has its own observation (``ObservedItemsFeed``) of its
/// terminals' agent states, a change adjusts the counts by that workspace's before and now, and ``agents`` is written
/// only when a machine gains its first or loses its last agent at a level.
@Observable @MainActor
final class AgentGlowTerminals {
    /// One workspace's terminal agents that work or wait, on its machine.
    nonisolated struct WorkspaceGlow: Equatable, Sendable {
        var machine: String
        var working: Int
        var needsYou: Int
    }

    /// The machines and levels some terminal agent has now. Written only when one comes or goes.
    private(set) var agents: Set<BackdropAgentGlow.Agent> = []

    /// How many terminal agents each machine has at each level.
    @ObservationIgnored private var counts: [BackdropAgentGlow.Agent: Int] = [:]
    @ObservationIgnored private var daemons: [ObjectIdentifier: DaemonService] = [:]
    @ObservationIgnored private var feed: ObservedItemsFeed<WorkspaceModel, WorkspaceGlow>?
    @ObservationIgnored private let enabled: @MainActor () -> Bool
    @ObservationIgnored private let workspaces: @MainActor () -> [(WorkspaceModel, DaemonService)]
    @ObservationIgnored private let machineName: @MainActor (DaemonService) -> String?

    /// - Parameters:
    ///   - enabled: whether the glow is on (`appearance.agentGlow`); off, no workspace is read.
    ///   - workspaces: every workspace on every machine (`MachineRegistry.allWorkspaces`).
    ///   - machineName: a machine's display name, the name its color is keyed by.
    init(enabled: @escaping @MainActor () -> Bool, workspaces: @escaping @MainActor () -> [(WorkspaceModel, DaemonService)],
         machineName: @escaping @MainActor (DaemonService) -> String?) {
        self.enabled = enabled
        self.workspaces = workspaces
        self.machineName = machineName
    }

    /// Starts following the workspaces (once).
    func start() {
        guard feed == nil else { return }
        let feed = ObservedItemsFeed<WorkspaceModel, WorkspaceGlow>(
            list: { [weak self] in self?.list() },
            // By object: a workspace the store replaced is a new model.
            id: { "\(ObjectIdentifier($0))" },
            item: { [weak self] workspace in self?.glow(of: workspace) },
            update: { [weak self] update in self?.apply(update) })
        self.feed = feed
        feed.start()
    }

    func stop() {
        feed?.stop()
        feed = nil
    }

    /// The workspaces while the glow is on (nil while off: nothing past the switch is read), keeping each one's machine.
    private func list() -> [WorkspaceModel]? {
        guard enabled() else { return nil }
        let listed = workspaces()
        daemons = Dictionary(listed.map { (ObjectIdentifier($0.0), $0.1) }, uniquingKeysWith: { first, _ in first })
        return listed.map(\.0)
    }

    /// One workspace's terminal agents that work or wait. It reads each tab's ``TabModel/agentState`` only, so a hook
    /// report's time or prompt wakes nothing.
    private func glow(of workspace: WorkspaceModel) -> WorkspaceGlow? {
        guard let daemon = daemons[ObjectIdentifier(workspace)] else { return nil }
        var glow = WorkspaceGlow(machine: machineName(daemon) ?? daemon.machineID, working: 0, needsYou: 0)
        for tab in workspace.screens.flatMap(\.panes).flatMap(\.tabs) {
            // A chat tab is an acpmux session: its lane already counts it.
            guard tab.agentSession == nil, !tab.dead, let state = tab.agentState else { continue }
            switch state {
            case .blocked: glow.needsYou += 1
            case .working: glow.working += 1
            case .idle, .done, .unknown: continue
            }
        }
        return glow
    }

    /// Takes one change of the feed: every workspace's glow after a pass over the list, or one workspace's.
    func apply(_ update: ObservedItemsFeed<WorkspaceModel, WorkspaceGlow>.Update) {
        switch update {
        case .items(let items):
            ObservationWork.visited(items.count, "AgentGlowTerminals.items")
            counts = [:]
            for item in items { add(item, 1) }
        case .item(let change):
            ObservationWork.visited(1, "AgentGlowTerminals.item")
            add(change.old, -1)
            add(change.new, 1)
        }
        let present = Set(counts.keys)
        if agents != present { agents = present }
    }

    private func add(_ glow: WorkspaceGlow, _ sign: Int) {
        for (level, count) in [(BackdropAgentGlow.Level.working, glow.working), (.needsYou, glow.needsYou)] where count > 0 {
            let key = BackdropAgentGlow.Agent(machine: glow.machine, level: level)
            let total = counts[key, default: 0] + sign * count
            counts[key] = total > 0 ? total : nil
        }
    }
}

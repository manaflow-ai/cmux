import CmuxNextCompat
import CmuxNextDaemon
import Observation

/// What every workspace's tabs add to the keep-awake hold, kept from the changes of ``KeepAwakeService``'s feed
/// (one item per workspace): whether some workspace has an agent at work, and the running commands. One workspace's
/// change adjusts the totals by that workspace's item before and now. Reading every workspace's item again at each
/// change (a `flatMap` and a `contains` over the feed's items) made one tab's change cost a pass over the session:
/// 1,451 workspaces in the session that showed it, at each command or agent fact that moved.
///
/// A reader inside Observation tracking reads ``agentsWorking`` and ``commandsRevision``: it is told when some
/// workspace starts or all stop working, and when a command changed, and of nothing else.
@Observable @MainActor final class KeepAwakeWorkTotals {
    typealias Update = ObservedItemsFeed<WorkspaceModel, KeepAwakeService.WorkspaceWork>.Update

    /// Some workspace has an agent at work. Written only when it changes.
    private(set) var agentsWorking = false
    /// Moves when some workspace's running commands changed: ``commands`` is to be read again.
    private(set) var commandsRevision: UInt64 = 0
    /// The workspaces with an agent at work.
    @ObservationIgnored private var working = 0
    /// The running commands of each workspace that has one, by the workspace's place in the feed's items.
    @ObservationIgnored private var running: [Int: [KeepAwakeCommands.Command]] = [:]

    /// The running commands of every workspace, in the feed's order. It passes over the workspaces that run a
    /// command, never the others.
    var commands: KeepAwakeCommands {
        ObservationWork.visited(running.count, "KeepAwakeWorkTotals.commands")
        return KeepAwakeCommands(commands: running.keys.sorted().flatMap { running[$0] ?? [] })
    }

    /// Takes one change of the feed: every item after a pass over the workspaces (the first read, a workspace that
    /// came or went), or the one workspace's item that changed.
    func apply(_ update: Update) {
        switch update {
        case .items(let items):
            ObservationWork.visited(items.count, "KeepAwakeWorkTotals.items")
            let before = running
            working = items.count(where: \.agentsWorking)
            running = [:]
            for (place, item) in items.enumerated() where !item.commands.isEmpty { running[place] = item.commands }
            if running != before { commandsRevision &+= 1 }
        case .item(let change):
            ObservationWork.visited(1, "KeepAwakeWorkTotals.item")
            if change.old.agentsWorking != change.new.agentsWorking { working += change.new.agentsWorking ? 1 : -1 }
            if change.old.commands != change.new.commands {
                running[change.position] = change.new.commands.isEmpty ? nil : change.new.commands
                commandsRevision &+= 1
            }
        }
        if agentsWorking != (working > 0) { agentsWorking = working > 0 }
    }
}

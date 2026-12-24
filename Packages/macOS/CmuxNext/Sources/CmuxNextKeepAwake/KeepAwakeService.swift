public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextWakeups
import Foundation

/// Holds off idle system sleep while an agent on this Mac works
/// (`sessions.keepAwake`), while a long terminal command runs when
/// `sessions.keepAwakeForCommands` is on, while phones can reach it (`phone.keepAwake`), or
/// while the Keep Mac Awake action is on. One activity
/// serves every reason, so the action and the setting never end each other's
/// hold. The display can still sleep, and closing the lid still sleeps the Mac.
public final class KeepAwakeService {
    public static let shared = KeepAwakeService()

    private(set) var policy = KeepAwakePolicy() {
        didSet { if policy != oldValue { apply() } }
    }
    private var activity: (any NSObjectProtocol)?
    private let power = PowerSourceMonitor()
    /// The setting and agent-work observation; app lifetime, cancelled never.
    private var observation: Task<Void, Never>?
    /// Each workspace's agent work and running commands, one observation per workspace: a tab that comes, goes or
    /// changes re-reads its own workspace only, never the session (a New Tab in a 60-workspace session cancelled
    /// and re-armed one tracking of every tab of the session in the key's turn, CMD-T BUDGET 2026-11-10).
    private var work: ObservedItemsFeed<WorkspaceModel, WorkspaceWork>?

    /// What one workspace's tabs add to the hold.
    nonisolated struct WorkspaceWork: Equatable, Sendable {
        var agentsWorking: Bool
        var commands: [KeepAwakeCommands.Command]
    }
    /// The running commands last seen, planned again when `recheck` fires.
    private var commands = KeepAwakeCommands()
    /// One deadline at a time: a young command comes of age or a counting one goes quiet
    /// (the plan's `recheck_ms`); cancelled when no command is young or counting.
    private let recheck = DemandTimer(owner: "keep-awake.commands")
    /// Called with what holds the Mac awake (the menu bar's Keeping Mac awake line), or nil when nothing does.
    private var onKeepingAwake: (@MainActor (MenuBarMenuState.KeepingAwake?) -> Void)?

    public static func defaultWaitForSettings() async {}

    /// Follows the setting, local agent work and the power source, and reports what holds to `onKeepingAwake`.
    /// Call once the settings controller exists; a second call does nothing.
    public func start(waitForSettings: @escaping @MainActor () async -> Void = KeepAwakeService.defaultWaitForSettings,
                      readSettings: @escaping @MainActor @Sendable () -> KeepAwakeSettings,
                      store: DaemonStore,
                      onKeepingAwake: (@MainActor (MenuBarMenuState.KeepingAwake?) -> Void)? = nil,
                      hasWorkingChat: @escaping @MainActor () -> Bool = { false },
                      tabsWorking: @escaping @MainActor @Sendable ([TabModel]) -> Bool = { _ in false }) {
        guard observation == nil else { return }
        self.onKeepingAwake = onKeepingAwake
        power.onChange = { [weak self] onBattery in self?.policy.onBattery = onBattery }
        policy.onBattery = power.start()
        // A hold taken before this (the Keep Mac Awake action, the iPhone host: keep-awake starts after the first
        // frame) began with no menu bar to tell; tell it now. A policy that did not change here applies nothing.
        apply()
        observation = Task { [weak self] in
            await waitForSettings()
            let totals = KeepAwakeWorkTotals()
            let work = Self.work(of: store, commands: { readSettings().commands }, tabsWorking: tabsWorking, totals: totals)
            self?.work = work
            work.start()
            // Four cells: the settings, the acpmux sessions (a chat with no tab showing it) and the workspaces' totals
            // (whether one works, and a count that moves when their commands change).
            for await (sessions, chatWorks, tabsWork, _) in ObservationStream({
                (readSettings(), hasWorkingChat(), totals.agentsWorking, totals.commandsRevision)
            }) {
                guard let self else { return }
                self.commands = totals.commands
                // One write, so the hold never drops between the fields.
                var next = self.policy
                (next.agents, next.phone) = (sessions.agents, sessions.phone)
                next.phoneWhileConnected = sessions.phoneWhileConnected
                // Some local agent runs a turn: an acpmux session works (with or without a tab showing it), or a tab
                // has agent hooks or an OSC 7501 `working` record. Other machines' agents keep that machine awake.
                next.agentsWorking = chatWorks || tabsWork
                next.commands = sessions.commands
                next.commandsRunning = self.planCommands()
                self.policy = next
            }
        }
    }

    /// Each workspace's agent work and running commands of `store`, one observation per workspace, added up in
    /// `totals` as they change; not started. `commands` is `sessions.keepAwakeForCommands`.
    static func work(of store: DaemonStore, commands: @escaping @MainActor @Sendable () -> Bool,
                     tabsWorking: @escaping @MainActor @Sendable ([TabModel]) -> Bool = { _ in false },
                     totals: KeepAwakeWorkTotals) -> ObservedItemsFeed<WorkspaceModel, WorkspaceWork> {
        ObservedItemsFeed<WorkspaceModel, WorkspaceWork>(
            list: { [weak store] in store?.workspaces },
            // By object: a workspace the store replaced is a new model.
            id: { "\(ObjectIdentifier($0))" },
            item: { workspace in
                let tabs = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
                // The command facts are read only while the setting is on, so off, no tab wakes this.
                let running = commands() ? KeepAwakeCommands.of(tabs) : KeepAwakeCommands()
                return WorkspaceWork(agentsWorking: tabsWorking(tabs), commands: running.commands)
            },
            // One workspace's change adjusts the totals by that workspace, with no pass over the others.
            update: { totals.apply($0) })
    }

    /// iPhones can reach this Mac now (`IPhoneHostService`).
    public func setIPhoneServing(_ serving: Bool) {
        policy.iPhoneServing = serving
    }

    /// A phone is linked to this Mac, or was under two minutes ago (`IPhoneHostService`): with
    /// `phone.keepAwakeWhileConnected` on, that holds on battery too.
    public func setPhoneLinked(_ linked: Bool) {
        policy.phoneLinked = linked
    }

    /// The Keep Mac Awake action: a second run turns it off.
    public func toggleManual() {
        policy.manual.toggle()
    }

    /// The commands that count now, from the Rust rule, and the one deadline it asks for.
    private func planCommands() -> Int {
        let plan = commands.plan()
        if let after = plan.recheckMs {
            recheck.schedule(after: .milliseconds(after)) { @MainActor [weak self] in
                guard let self else { return }
                self.policy.commandsRunning = self.planCommands()
            }
        } else {
            recheck.cancel()
        }
        return plan.running
    }

    private func apply() {
        if policy.holds, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "cmux keeps this Mac awake")
        } else if !policy.holds, let held = activity {
            ProcessInfo.processInfo.endActivity(held)
            activity = nil
        }
        // The menu bar's line: what holds, nil once nothing does.
        onKeepingAwake?(activity == nil ? nil
            : MenuBarMenuState.KeepingAwake(commands: policy.countedCommands, setting: policy.setting))
    }
}

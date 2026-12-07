import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextSettings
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
    /// The running commands last seen, planned again when `recheck` fires.
    private var commands = KeepAwakeCommands()
    /// One deadline at a time: a young command comes of age or a counting one goes quiet
    /// (the plan's `recheck_ms`); cancelled when no command is young or counting.
    private let recheck = DemandTimer(owner: "keep-awake.commands")
    /// The menu bar item, told what holds the Mac awake (its Keeping Mac awake line).
    private weak var menuBar: MenuBarExtra?

    /// Follows the setting, local agent work and the power source, and tells `menuBar` what holds.
    /// Call once the settings controller exists; a second call does nothing.
    public func start(settings: SettingsController, store: DaemonStore, menuBar: MenuBarExtra? = nil) {
        guard observation == nil else { return }
        self.menuBar = menuBar
        power.onChange = { [weak self] onBattery in self?.policy.onBattery = onBattery }
        policy.onBattery = power.start()
        // A hold taken before this (the Keep Mac Awake action, the iPhone host: keep-awake starts after the first
        // frame) began with no menu bar to tell; tell it now. A policy that did not change here applies nothing.
        apply()
        observation = Task { [weak self] in
            await settings.waitForLoad(atLeast: 1)
            // Driven directly from `store.sparse.activeWorkTabs` (0 per-workspace Tasks; inspects
            // only active tabs inside `ObservationStream` so `lastOutputMs`, `dead`, `commandRecheck`,
            // and `programStatus` updates on active tabs wake KeepAwake without touching idle tabs).
            for await snapshot in ObservationStream({
                let sessions = settings.prefs.slice(\.sessions)
                let chatWorks = AgentTurnStateStore.shared.hasWorkingSession
                let activeTabs = store.sparse.activeWorkTabs
                let cmds = sessions.keepAwakeForCommands ? KeepAwakeCommands.of(activeTabs) : KeepAwakeCommands()
                let working = chatWorks || StatusMapping.shared.isWorking(tabs: activeTabs)
                return (sessions: sessions, commands: cmds, working: working)
            }) {
                guard let self else { return }
                self.commands = snapshot.commands
                var next = self.policy
                (next.agents, next.phone) = (snapshot.sessions.keepAwake, snapshot.sessions.phoneKeepAwake)
                next.phoneWhileConnected = snapshot.sessions.phoneKeepsAwakeWhileConnected
                next.agentsWorking = snapshot.working
                next.commands = snapshot.sessions.keepAwakeForCommands
                next.commandsRunning = self.planCommands()
                self.policy = next
            }
        }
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
        menuBar?.keepingAwake = activity == nil ? nil
            : MenuBarMenuState.KeepingAwake(commands: policy.countedCommands, setting: policy.setting)
    }
}

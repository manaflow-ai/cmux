import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextSettings
import CmuxNextWakeups
import CmuxNextWindowRules
import Foundation

/// Recently closed retention (reopen-closed.md S1b): keeps each connected
/// daemon's closed history within `history.closed.maxGroups` and
/// `history.closed.maxAgeDays`. The daemons store no limit, so this compares
/// each mirror with the limits whenever either changes, and sends
/// `closed.delete` when one is over: at most once a minute per machine. A
/// deadline per machine checks again when the minute is up, when its oldest
/// group passes `maxAgeDays`, an hour after a failed delete (an older daemon
/// refuses the fields), or hourly while its mirror is full (it then cannot
/// see the oldest groups); nothing wakes in between.
final class ClosedHistoryRetention {
    private weak var services: AppServices?
    private var observation: Task<Void, Never>?
    private var deadlines: [String: DemandTimer] = [:]
    private var lastPrune: [String: ContinuousClock.Instant] = [:]
    private var limits = ClosedRetention(maxGroups: 0, maxAgeDays: 0)
    private static let interval = Duration.seconds(60)
    private static let retry = Duration.seconds(3600)

    init(services: AppServices) {
        self.services = services
    }

    /// Starts applying the limits in `settings`.
    func start(settings: SettingsController) {
        guard let machines = services?.machines else { return }
        observation = Task { [weak self] in
            for await state in ObservationStream({ Self.state(settings: settings, daemons: machines.daemons) }) {
                self?.sync(state)
            }
        }
    }

    /// What a check depends on: the limits, and each connected daemon's
    /// closed history (count and oldest close).
    private struct SyncState: Sendable, Equatable {
        var limits: ClosedRetention
        var machines: [String: Summary]

        struct Summary: Sendable, Equatable {
            var count: Int
            var oldestMs: UInt64?
        }
    }

    private static func state(settings: SettingsController, daemons: [DaemonService]) -> SyncState {
        let setting = ClosedHistoryRetentionSetting(root: settings.snapshot.root)
        var machines: [String: SyncState.Summary] = [:]
        for daemon in daemons where daemon.store.servesStateResources {
            guard case .connected = daemon.store.connectionState else { continue }
            let items = daemon.store.closedItems
            machines[daemon.machineID] = SyncState.Summary(count: items.count, oldestMs: items.map(\.closedAtMs).min())
        }
        return SyncState(limits: ClosedRetention(maxGroups: setting.maxGroups, maxAgeDays: setting.maxAgeDays),
                         machines: machines)
    }

    private func sync(_ state: SyncState) {
        limits = state.limits
        lastPrune = lastPrune.filter { state.machines[$0.key] != nil }
        for (machine, timer) in deadlines where state.machines[machine] == nil {
            timer.cancel()
            deadlines[machine] = nil
        }
        check(Set(state.machines.keys))
    }

    private func check(_ machines: Set<String>) {
        let nowMs = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        for daemon in services?.machines.daemons ?? [] where machines.contains(daemon.machineID) {
            guard daemon.store.servesStateResources, case .connected = daemon.store.connectionState else { continue }
            let machine = daemon.machineID
            let items = daemon.store.closedItems
            let plan = Self.plan(limits, items, nowMs: nowMs)
            guard let prune = plan.prune else {
                // Within the limits: check again when the oldest group gets too old.
                if let afterMs = plan.afterMs {
                    recheck(machine, after: .milliseconds(afterMs))
                } else {
                    deadlines[machine]?.cancel()
                }
                continue
            }
            if let last = lastPrune[machine], last.duration(to: .now) < Self.interval {
                recheck(machine, after: Self.interval - last.duration(to: .now))
                continue
            }
            lastPrune[machine] = .now
            if limits.maxAgeDays > 0, items.count >= SessionStateMirror.closedLimit {
                recheck(machine, after: Self.retry)
            } else {
                deadlines[machine]?.cancel()
            }
            daemon.send("closed.delete", onFailure: { [weak self] _ in self?.recheck(machine, after: Self.retry) }) { connection in
                try await connection.state.pruneClosed(prune)
            }
        }
    }

    private struct Facts: Encodable { var maxGroups, maxAgeDays, count: Int, full: Bool, oldestMs: UInt64?, nowMs: UInt64 }
    private struct Plan: Decodable { var prune: ClosedRetention.Prune?, afterMs: Int64? }

    /// What to delete, or when to look again (cmux-window-rules `closed_retention::plan`).
    private static func plan(_ limits: ClosedRetention, _ items: [ClosedItem], nowMs: UInt64) -> Plan {
        let facts = Facts(maxGroups: limits.maxGroups, maxAgeDays: limits.maxAgeDays, count: items.count,
                          full: items.count >= SessionStateMirror.closedLimit, oldestMs: items.map(\.closedAtMs).min(), nowMs: nowMs)
        return WindowRules().call("window_closed_retention_plan", facts, as: Plan.self) ?? Plan(prune: nil, afterMs: nil)
    }

    private func recheck(_ machine: String, after delay: Duration) {
        let timer = deadlines[machine] ?? DemandTimer(owner: "closed-retention")
        deadlines[machine] = timer
        timer.schedule(after: delay) { @MainActor [weak self] in self?.check([machine]) }
    }
}

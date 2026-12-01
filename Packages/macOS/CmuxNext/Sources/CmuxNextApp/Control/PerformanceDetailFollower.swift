import CmuxNextCompat
import CmuxNextControl
import CmuxNextSettings

/// Follows Settings > Privacy and Security > Record Performance Detail (`diagnostics.performanceDetail`,
/// ``PerformanceDetailSetting``) into ``PerfProbes/setStanding(_:)``: on, the probes stay on and a `perf.record`
/// window stays open, so `cmux app perf doctor` names each pass's share and the stalls over 100 ms with their
/// stacks, no `--record` or dSYM step first. Off by default; nothing it records is written or sent.
///
/// Leo, 2026-11-30: "we should be able to keep having opt in logs and whatever and have good tools (hell even have
/// cmux doctor or some shit) output useful logs and timing measurements and be able to see where our frames and
/// cpu/ram go".
@MainActor
final class PerformanceDetailFollower {
    private var observation: Task<Void, Never>?

    /// Starts following `settings` once it has loaded; the value at that load applies at once.
    init(settings: SettingsController, probes: PerfProbes) {
        // task-owner: lives as long as AppControl; event-driven (Observation), one setStanding per change.
        observation = Task { [weak settings, weak probes] in
            guard let settings else { return }
            await settings.waitForLoad(atLeast: 1)
            for await on in ObservationStream({ settings.snapshot.performanceDetail }) {
                guard let probes else { return }
                probes.setStanding(on)
            }
        }
    }

    deinit { observation?.cancel() }
}

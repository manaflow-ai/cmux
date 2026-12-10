import CmuxNextWakeups
import Foundation

/// A slow snapshot on demand, for a proof that needs one (DEBUG builds only; a release build never waits): with
/// `CMUX_NEXT_TEST_RESYNC_DELAY_MS=N` in the app's environment, every resync holds its snapshot N ms before the
/// store applies it. A workspace list of 1,480 workspaces made that gap about 0.5 s by itself (Aziz 2026-12-07): a
/// tab dropped on a pane's edge showed back in its old strip for as long. With the variable set the same gap is as
/// long as the proof asks, with a handful of workspaces. Read once; off unless set to a whole number above zero;
/// clamped to `limit`. The `CMUX_NEXT_` prefix keeps it through LaunchIdentity.stripInheritedEnvironment.
enum ResyncTestDelay {
    static let variable = "CMUX_NEXT_TEST_RESYNC_DELAY_MS"
    /// The longest hold, whatever the variable says.
    static let limit = 5000

    /// The hold `environment` asks for, in ms; nil when it asks for none.
    static func milliseconds(in environment: [String: String]) -> Int? {
        guard let text = environment[variable]?.trimmingCharacters(in: .whitespaces), let value = Int(text), value > 0 else { return nil }
        return min(value, limit)
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    private static let asked = milliseconds(in: ProcessInfo.processInfo.environment)
    #else
    private static let asked: Int? = nil
    #endif

    /// Waits the hold on a one-shot DemandTimer deadline; returns at once when none is asked for.
    @MainActor static func elapse() async {
        guard let asked else { return }
        let timer = DemandTimer(owner: "DaemonStore.resync.test_delay")
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in timer.schedule(after: .milliseconds(asked)) { done.resume() } }
        timer.cancel() // after the fire, a no-op; it keeps the timer alive until then
    }
}

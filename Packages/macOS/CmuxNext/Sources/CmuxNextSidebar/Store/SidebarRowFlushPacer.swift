import CmuxNextWakeups

/// Leading-edge + one-shot `DemandTimer` pacer for `SidebarRowFeed` flushes.
///
/// The first dirty change after quiet schedules immediately on the next display frame (0 ms added
/// latency). Rapid follow-up changes within `minInterval` coalesce onto one `DemandTimer` off the
/// 120 Hz display link, leaving zero timers armed once idle (plans/cmux-next/idle-wakeups.md).
@MainActor
final class SidebarRowFlushPacer {
    private let minInterval: Duration
    private let elapsed: () -> Duration
    private let timer: DemandTimer
    private var generation: UInt64 = 0
    private var lastFlush: Duration?

    init(minInterval: Duration, clock: any Clock<Duration>) {
        self.minInterval = minInterval
        self.elapsed = Self.makeElapsed(clock)
        self.timer = DemandTimer(owner: "SidebarRowFeed.pace", clock: clock)
    }

    private static func makeElapsed<C: Clock>(_ clock: C) -> () -> Duration where C.Duration == Duration {
        let origin = clock.now
        return { origin.duration(to: clock.now) }
    }

    var isScheduled: Bool { timer.isScheduled }

    /// Schedules `scheduleFrame` immediately on the leading edge, or after the remaining pace window.
    func requestFlush(scheduleFrame: @escaping @MainActor () -> Void, hasDirty: @escaping @MainActor () -> Bool,
                      clearScheduled: @escaping @MainActor () -> Void) {
        if minInterval > .zero, let lastFlush {
            let since = elapsed() - lastFlush
            if since < minInterval {
                generation &+= 1
                let token = generation
                timer.schedule(after: minInterval - since, reason: "row-flush pace") { @MainActor [weak self] in
                    guard let self, token == self.generation else { return }
                    guard hasDirty() else { return clearScheduled() }
                    scheduleFrame()
                }
                return
            }
        }
        scheduleFrame()
    }

    func recordFlush() {
        if minInterval > .zero { lastFlush = elapsed() }
    }

    func cancel() {
        generation &+= 1
        timer.cancel()
    }

    func reset() {
        cancel()
        lastFlush = nil
    }
}

import CmuxNextCompat

/// One main-actor hop for every Observation fire that lands before it runs.
///
/// The control caches keep one tracking per workspace (``ControlWorkspaceInfoCache``,
/// ``ControlTabTitleCache``). A source every workspace's build reads (an app-wide title store)
/// fires all of them in one mutation. Each fire queued its own hop to `onStale`, and with a CLI
/// read waiting each hop published at once: one change made N publishes in a row, each walking
/// the topology and the stale entries again (hang-watch ca1a7635cf, 4.1 s and 4.3 s on Leo's
/// NIGHTLY). Fires before the hop runs now share it; a fire after it starts queues the next one.
final class StaleHop: Sendable {
    private let pending = Mutex(false)
    /// Hops queued since the hop was made (tests read the delta).
    private let queuedCount = Mutex(0)

    init() {}

    /// Queues `run` on the main actor unless a hop is already queued. Safe to call from inside
    /// the mutation that fired the tracking (any thread).
    func request(_ run: @escaping @MainActor @Sendable () -> Void) {
        let first = pending.withLock { pending in
            defer { pending = true }
            return !pending
        }
        guard first else { return }
        queuedCount.withLock { $0 += 1 }
        // task-owner: none needed; a one-shot hop whose closure holds its cache weakly and ends after one publish.
        Task { @MainActor in
            self.pending.withLock { $0 = false } // before `run`: a fire during the publish queues the next hop
            run()
        }
    }

    var queued: Int { queuedCount.withLock { $0 } }
}

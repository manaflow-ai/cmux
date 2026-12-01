import CmuxNextCompat

/// One main-actor hop for any number of stale marks fired before it runs.
///
/// The snapshot caches mark an entry stale synchronously, inside the mutation, then hop to the main actor to
/// schedule a publish. Each mark used to start its own hop, and with a CLI read waiting on its write barrier every
/// hop ran a full publish: a batch that changed N workspaces (an agent turn-state or title burst across machines)
/// built the topology N times on one main-actor stretch, each build copying every workspace's value
/// (hang-watch d5096048ea, cmuxterm-hq#45011: 2.9 s and 6.1 s on cosmic-gray). Now the marks before the hop runs
/// share it, so that batch publishes once.
final class ControlStaleHop: Sendable {
    private let pending = Mutex(false)
    /// Set once by `bind` (an owner binds after its own init, to hold itself weakly).
    private let run: Mutex<(@MainActor @Sendable () -> Void)?>

    init(_ run: (@MainActor @Sendable () -> Void)? = nil) {
        self.run = Mutex(run)
    }

    /// What the hop runs.
    func bind(_ run: @escaping @MainActor @Sendable () -> Void) {
        self.run.withLock { $0 = run }
    }

    /// Schedules the hop unless one is already pending. Safe inside a mutation, from any thread.
    nonisolated func fire() {
        let first = pending.withLock { pending in
            defer { pending = true }
            return !pending
        }
        guard first else { return }
        // task-owner: none needed; a one-shot hop that ends after one `run`, shared by every mark before it.
        Task { @MainActor [self] in
            // Cleared before `run`: a mark that `run`'s own work fires schedules the next hop.
            pending.withLock { $0 = false }
            run.withLock { $0 }?()
        }
    }
}

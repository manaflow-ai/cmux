public import Observation

/// `withObservationTracking` for a computation that also runs for reasons it does not observe (a notification, a
/// stale read), keeping one registration armed at a time. The registration has no cancel: it stays on every value the
/// computation read until one of them changes. Arming a new one on each run while the last had not fired piled them up,
/// and the first write of a shared value then cancelled every one on the main thread (cmuxterm-hq#6338, stack 2:
/// one per CLI read of the control snapshot before the launch restore, 2.4-2.6 s for the restore's first registry write).
///
/// While the armed registration has not fired, nothing the computation read changed, so a run over the same `shape`
/// (what the computation walks without observing it, such as windows, their mounted content and the active one) reads the same values and runs
/// untracked. A run over another shape arms again, so what it reads is tracked too, and the registration it replaces is
/// cancelled first (``CancellableTracking``): re-armed beside it, the old one stayed in every registrar it read until one
/// of its values changed, one more per shape change.
@MainActor
public final class SingleArmedTracking {
    /// Set when a registration is armed, cleared by its change callback (not main-actor isolated).
    nonisolated private let armed = Atomic<Bool>(false)
    /// The registration armed last; cancelled before the next one is armed.
    private var registration: CancellableTracking?
    private var shape: [ObjectIdentifier] = []
    /// Registrations armed since init (tests, debug).
    public private(set) var armings = 0

    public init() {}

    /// The owner is gone: its armed registration would stay until a value it read changes.
    deinit { registration?.cancel() }

    /// Registrations this tracker armed that have not fired or been cancelled: 0 or 1 (tests).
    public var armedRegistrations: Int { registration.map { $0.isEnded ? 0 : 1 } ?? 0 }

    /// The next ``track(shape:_:onChange:fileID:line:)`` arms again though the armed registration has not fired: an untracked
    /// run found a result that registration did not predict (it read a value no registration observes). The next arming
    /// cancels the old registration; call this only on such a result, never on every run (each call costs a tracked run).
    public func rearm() { armed.store(false, ordering: .releasing) }

    /// `apply`, tracked unless the armed registration covers it; `onChange` runs once when a value the armed
    /// registration read is about to change (synchronously inside the mutation, like `withObservationTracking`'s).
    public func track<T>(shape: [ObjectIdentifier], _ apply: () -> T, onChange: @escaping @Sendable () -> Void,
                         fileID: StaticString = #fileID, line: UInt = #line) -> T {
        if armed.load(ordering: .acquiring), shape == self.shape { return apply() }
        armed.store(true, ordering: .releasing)
        self.shape = shape
        armings += 1
        registration?.cancel()
        let instance = ObjectIdentifier(self), site = ObservationSite(fileID: fileID, line: line)
        let (value, next) = site.tracking {
            CancellableTracking.track(apply) { [weak self] in
                site.woke()
                ObservationWakes.record(site: site, instance: instance)
                self?.armed.store(false, ordering: .releasing)
                onChange()
            }
        }
        registration = next
        return value
    }
}

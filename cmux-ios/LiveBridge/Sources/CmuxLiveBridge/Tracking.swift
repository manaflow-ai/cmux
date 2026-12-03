import Observation

/// Mirrors old `@Observable` state into an adapter: runs `apply` now and again after every change
/// to anything `apply` read, until cancelled or released.
///
/// The old data plane is observed with Observation (it has no change streams), so each adapter
/// reads what it maps inside one of these and writes the mapped values to its own properties.
/// `apply` must not write what it reads from the old layer, or it runs forever; use `Watch` for that.
@MainActor
final class Tracking {
    private let apply: @MainActor () -> Void
    private var isActive = true

    init(_ apply: @escaping @MainActor () -> Void) {
        self.apply = apply
        arm()
    }

    func cancel() { isActive = false }

    private func arm() {
        guard isActive else { return }
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            // onChange fires before the value is set (willSet): read again on the next main turn.
            Task { @MainActor [weak self] in self?.arm() }
        }
    }
}

/// Runs `changed` each time `value` changes (the first value included), on the next main turn and
/// outside the observed scope: what `changed` reads or writes never re-triggers it.
@MainActor
final class Watch<Value: Equatable & Sendable> {
    private var last: Value?
    private var tracking: Tracking?

    init(_ value: @escaping @MainActor () -> Value, _ changed: @escaping @MainActor (Value) -> Void) {
        tracking = Tracking { [weak self] in
            let next = value()
            guard let self, self.last != next else { return }
            self.last = next
            Task { @MainActor in changed(next) }
        }
    }
}

/// Waits until `condition` holds (re-read whenever something it read changes) or `timeout` passes.
/// Returns whether it holds.
@MainActor
func waitUntil(timeout: Duration, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
    if condition() { return true }
    let met = AsyncStream<Void> { continuation in
        let tracking = Tracking { if condition() { continuation.yield() } }
        continuation.onTermination = { _ in Task { @MainActor in tracking.cancel() } }
    }
    await withTaskGroup(of: Void.self) { group in
        group.addTask { for await _ in met { return } }
        // A bound on the wait, not a way to wait: the condition ends it first.
        group.addTask { try? await Task.sleep(for: timeout) }
        await group.next()
        group.cancelAll()
    }
    return condition()
}

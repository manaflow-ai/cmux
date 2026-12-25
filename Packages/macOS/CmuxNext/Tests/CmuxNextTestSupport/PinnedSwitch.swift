public import Testing

/// Runs each test of a suite inside a process-wide switch's slot (``SwitchSlot``). A trait with a `pin` (the suite
/// tests one value of the switch) shares the slot with the other pinned tests: the first to come in sets the value,
/// the last to leave gives it back with `restore`, and they run in parallel. A trait without one (the suite sets the
/// switch in its own tests' bodies) holds the slot alone, and `restore` gives the switch back after each test. The
/// release runs when the test throws too.
///
/// For a mode one singleton holds for the whole test process (in-tree Chromium pages, `InTreePages`): every suite of
/// every target runs in one process, in parallel, and a test's `await`s and run-loop spins let other tests' main-actor
/// work run in the middle of it. So a test that sets the mode never runs beside one that needs it pinned, and pinned
/// tests never change it under each other. Every pinned trait of one slot pins the same value. Each target names its
/// traits (`.inTreePagesOff`, `.inTreePagesHeld`), since this target imports no product module; the slot is this
/// target's, so it is one per process.
public nonisolated struct PinnedSwitch: SuiteTrait, TestTrait, TestScoping {
    let slot: SwitchSlot
    let pin: (@MainActor @Sendable () -> Void)?
    let restore: @MainActor @Sendable () -> Void

    /// - Parameters:
    ///   - slot: The switch's one slot.
    ///   - pin: Sets the switch to the suite's value (shared with the slot's other pinned tests); nil for a suite whose
    ///     tests set it in their own bodies (each holds the slot alone).
    ///   - restore: Gives the switch back: after the last pinned test leaves, or after each holding test.
    public init(slot: SwitchSlot, pin: (@MainActor @Sendable () -> Void)?, restore: @escaping @MainActor @Sendable () -> Void) {
        self.slot = slot
        self.pin = pin
        self.restore = restore
    }

    public var isRecursive: Bool { true }

    /// One scope per test function; never for the suite itself, which would hold the slot while its tests wait for it.
    public func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        test.isSuite || testCase != nil ? nil : self
    }

    @concurrent public func provideScope(for test: Test, testCase: Test.Case?,
                                         performing function: @concurrent @Sendable () async throws -> Void) async throws {
        let shared = pin != nil
        await slot.acquire(shared: shared, pin: pin)
        do {
            try await function()
        } catch {
            await slot.release(shared: shared, restore: restore)
            throw error
        }
        await slot.release(shared: shared, restore: restore)
    }
}

/// One process-wide switch's slot: pinned tests share it, a test that sets the switch holds it alone. First come, first
/// served (a waiting holder is not passed by pinned tests that come after it), no busy waiting. On the main actor, so
/// the pin runs in the same turn as the grant and the restore in the same turn as the last release: no test runs
/// between them.
@MainActor public final class SwitchSlot {
    /// In-tree Chromium pages (`InTreePages.shared`).
    public nonisolated static let inTreePages = SwitchSlot()
    /// The design settings singleton (`DesignSettings.shared`): a test that changes it holds the slot alone.
    public nonisolated static let designSettings = SwitchSlot()

    private struct Waiter {
        let shared: Bool
        let pin: (@MainActor @Sendable () -> Void)?
        let go: CheckedContinuation<Void, Never>
    }

    private var sharers = 0
    private var held = false
    private var waiting: [Waiter] = []

    public nonisolated init() {}

    /// Runs `body` holding the slot alone (no pinned or held test beside it); `restore` runs after, on a throw too.
    public func held(restore: @MainActor @Sendable () -> Void,
                     _ body: @concurrent @Sendable () async throws -> Void) async throws {
        await acquire(shared: false, pin: nil)
        do { try await body() } catch { release(shared: false, restore: restore); throw error }
        release(shared: false, restore: restore)
    }

    /// Runs `body` holding the slot alone, capturing state only after the slot is acquired so a queued test cannot
    /// restore the state that another holder was using while it waited.
    public func held<State: Sendable>(capture: @MainActor @Sendable () -> State,
                                      restore: @escaping @MainActor @Sendable (State) -> Void,
                                      _ body: @concurrent @Sendable (State) async throws -> Void) async throws {
        await acquire(shared: false, pin: nil)
        let state = capture()
        do {
            try await body(state)
        } catch {
            release(shared: false, restore: { restore(state) })
            throw error
        }
        release(shared: false, restore: { restore(state) })
    }

    func acquire(shared: Bool, pin: (@MainActor @Sendable () -> Void)?) async {
        if waiting.isEmpty, grant(shared: shared, pin: pin) { return }
        await withCheckedContinuation { waiting.append(Waiter(shared: shared, pin: pin, go: $0)) }
    }

    /// Leaves the slot (the last sharer, or the holder, restores the switch), then admits the waiters it now can, in
    /// order.
    func release(shared: Bool, restore: @MainActor @Sendable () -> Void) {
        if shared {
            sharers -= 1
            if sharers == 0 { restore() }
        } else {
            held = false
            restore()
        }
        while let next = waiting.first, grant(shared: next.shared, pin: next.pin) {
            waiting.removeFirst()
            next.go.resume()
        }
    }

    /// Takes the slot if it is free for this kind of test; the first sharer, or a holder, runs its pin.
    private func grant(shared: Bool, pin: (@MainActor @Sendable () -> Void)?) -> Bool {
        guard !held, shared || sharers == 0 else { return false }
        if shared { sharers += 1 } else { held = true }
        if !shared || sharers == 1 { pin?() }
        return true
    }
}

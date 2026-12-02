public import Testing

/// Runs each test of a suite holding a process-wide switch: the test takes the switch's slot (``SwitchSlot``), `pin`
/// sets the switch on the main actor, the test runs, `restore` gives the switch back, and the slot goes to the next
/// waiting test. `restore` and the release run when the test throws too.
///
/// For a mode one singleton holds for the whole test process (in-tree Chromium pages, `InTreePages`): every suite of
/// every target runs in one process, in parallel, and a test's `await`s and run-loop spins let other tests' main-actor
/// work run in the middle of it. A test that pins the mode, or sets it in its body, holds the slot for its whole run,
/// so no other such test changes the mode under it. Each target names its traits (`.inTreePagesOff`,
/// `.inTreePagesHeld`), since this target imports no product module; the slot is this target's, so it is one per
/// process.
public nonisolated struct PinnedSwitch: SuiteTrait, TestTrait, TestScoping {
    let slot: SwitchSlot
    let pin: (@MainActor @Sendable () -> Void)?
    let restore: @MainActor @Sendable () -> Void

    /// - Parameters:
    ///   - slot: The switch's one slot.
    ///   - pin: Sets the switch before the test; nil for a test that sets it in its own body.
    ///   - restore: Gives the switch back after the test.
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
        await slot.acquire()
        if let pin { await pin() }
        do {
            try await function()
        } catch {
            await restore()
            await slot.release()
            throw error
        }
        await restore()
        await slot.release()
    }
}

/// One process-wide switch's slot: FIFO, no busy waiting.
public actor SwitchSlot {
    /// In-tree Chromium pages (`InTreePages.shared`).
    public nonisolated static let inTreePages = SwitchSlot()

    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    func acquire() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the slot to the longest waiter, or frees it.
    func release() {
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

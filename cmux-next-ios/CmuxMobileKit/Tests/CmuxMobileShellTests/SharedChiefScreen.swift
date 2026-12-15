#if os(iOS)
import Testing

/// Runs a test alone among the tests that use the process's one Chief (`ChiefSources.shared`) the way a
/// screen does: a test that hosts the real shell in a window shows the Chief tab's root, a
/// `ChiefConversationScreen`, and that screen takes the Chief's carried message box as it appears
/// (`restoreCarriedComposer`) and becomes where new text goes (`unsentTextSink`). Swift Testing runs
/// suites in parallel in one process, so a shell window shown by `ShellAttachesLiveOnColdLaunchTests`
/// while `MessageChiefNoSheetTests` waited for the move to the Chief tab took the text that test then
/// read (base reds of 2026-12-15: `carried?.text → nil`). `.serialized` orders one suite's tests
/// only; this orders every test that carries this trait, across suites, one at a time.
struct SharedChiefScreen: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    /// Once per test, and once per case of a parameterized one; never around a whole suite (that
    /// would hold the lock while its own tests wait for it).
    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        guard !test.isSuite else { return nil }
        return test.isParameterized && testCase == nil ? nil : self
    }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        await SharedChiefScreenLock.shared.acquire()
        do {
            try await function()
        } catch {
            await SharedChiefScreenLock.shared.release()
            throw error
        }
        await SharedChiefScreenLock.shared.release()
    }
}

extension Trait where Self == SharedChiefScreen {
    /// One test at a time among those that show the shell's Chief or read its carried message box.
    static var sharedChiefScreen: Self { SharedChiefScreen() }
}

/// First come, first served: each waiter is resumed in turn as the holder releases.
actor SharedChiefScreenLock {
    static let shared = SharedChiefScreenLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        guard !waiters.isEmpty else {
            held = false
            return
        }
        waiters.removeFirst().resume()
    }
}
#endif

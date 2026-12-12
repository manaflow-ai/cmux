#if os(iOS)
@testable import CmuxMobileDesign
import Testing
import UIKit

/// The process's first text view is built in an idle moment after launch, once, and never in the
/// turn that asked (`TextInputWarmup`): a first open of the Chief tab does not pay for it.
@MainActor @Suite struct TextInputWarmupTests {
    @MainActor private final class Count {
        var value = 0
    }

    @Test func theTextViewIsBuiltOnceWhenTheMainThreadIdles() async throws {
        let built = Count()
        let warmup = TextInputWarmup(build: { built.value += 1 })
        warmup.schedule()
        warmup.schedule()
        #expect(built.value == 0, "nothing in the turn that asked")
        #expect(!warmup.isWarm)
        let deadline = ContinuousClock.now + .seconds(10)
        while built.value == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(built.value == 1)
        #expect(warmup.isWarm)
        warmup.schedule()
        try await Task.sleep(for: .milliseconds(150))
        #expect(built.value == 1, "once, however often it is asked for")
    }

    @Test func theDefaultBuildsATextView() async throws {
        let warmup = TextInputWarmup()
        warmup.schedule()
        let deadline = ContinuousClock.now + .seconds(10)
        while !warmup.isWarm, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(warmup.isWarm)
    }
}
#endif

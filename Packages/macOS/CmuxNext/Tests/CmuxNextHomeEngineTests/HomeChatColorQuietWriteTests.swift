import CmuxHomeRender
import CmuxNextHomeModel
import CmuxNextTestSupport
import Foundation
import Observation
import os
import Testing

/// Repeated no-op resets on `HomeChatColorStore` trigger 0 `@Observable` invalidations.
@MainActor @Suite struct HomeChatColorQuietWriteTests {
    @Test func repeatedEmptyResetTriggersZeroInvalidations() throws {
        let defaults = try #require(UserDefaults(testSuiteName: "HomeChatColorQuietWriteTests.\(UUID().uuidString)"))
        let store = HomeChatColorStore(defaults: defaults)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<1_000 {
            withObservationTracking {
                _ = store.chats
            } onChange: {
                count.withLock { $0 += 1 }
            }
            store.set(HomeBubbleColors(), for: "chat-1")
        }
        let elapsed = start.duration(to: clock.now)
        let micros = Double(elapsed.components.seconds) * 1_000_000
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000
        #expect(count.withLock { $0 } == 0)

        // Real color write and subsequent clear each fire exactly 1 invalidation.
        let setCount = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = store.chats } onChange: { setCount.withLock { $0 += 1 } }
        try store.apply(["sent": "#3366cc"], reset: false, to: "chat-1")
        #expect(setCount.withLock { $0 } == 1)

        let clearCount = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = store.chats } onChange: { clearCount.withLock { $0 += 1 } }
        store.set(HomeBubbleColors(), for: "chat-1")
        #expect(clearCount.withLock { $0 } == 1)

        print(String(
            format: "quiet-write bench HomeChatColorStore: resetNoOp=%d/1000 (%.1fus)",
            count.withLock { $0 }, micros
        ))
    }
}

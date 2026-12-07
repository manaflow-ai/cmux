#if os(iOS)
import CmuxMobileDesign
import Testing
@testable import CmuxMobileAgentChat

/// cmux#74478: a chat still loading never asks the person to Try Again (its only answer is yes).
/// Past the shared quiet bound it says so in one quiet line and reads the chat again on its own,
/// with a jittered backoff so chats loading together do not retry in step.
@MainActor @Suite struct AgentChatLoadingRetryTests {
    @Test func theQuietLineAndFirstRetryWaitTheSharedBound() {
        #expect(AgentChatLoadingState.slowAfter == QuietStatusGate.threshold)
    }

    @Test func retriesBackOffToAMinute() {
        let delays = (0..<6).map { AgentChatLoadingState.retryDelay(after: $0, jitter: 1) }
        #expect(delays == [.seconds(10), .seconds(20), .seconds(40), .seconds(60), .seconds(60), .seconds(60)])
    }

    @Test func jitterStaysWithinAFifth() {
        #expect(AgentChatLoadingState.retryDelay(after: 0, jitter: 0.8) == .seconds(8))
        #expect(AgentChatLoadingState.retryDelay(after: 0, jitter: 1.2) == .seconds(12))
        // Out-of-range jitter is clamped, never a hot loop or an endless wait.
        #expect(AgentChatLoadingState.retryDelay(after: 0, jitter: 0) == .seconds(8))
        #expect(AgentChatLoadingState.retryDelay(after: 9, jitter: 5) == .seconds(72))
        #expect(AgentChatLoadingState.retryDelay(after: -3, jitter: 1) == .seconds(10))
    }
}
#endif

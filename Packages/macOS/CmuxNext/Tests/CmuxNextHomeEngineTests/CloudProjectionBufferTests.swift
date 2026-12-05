import Testing
@testable import CmuxNextHomeEngine

/// Keeps the two projection queues small enough that a stalled Home consumer
/// cannot retain thousands of heavyweight cloud page events.
@Suite struct CloudProjectionBufferTests {
    @Test func cloudProjectionBufferIsBounded() {
        #expect(CloudHomeSource.eventBuffer == 128)
    }
}

// PROOF ONLY, never to land: a test that is killed while it runs, to show what the ios-kit step reports for it.
#if os(iOS)
import Darwin
import Foundation
import Testing

@Suite struct ProofInFlightKillTests {
    /// Sleeps well past its own one-minute limit: does Xcode enforce `.timeLimit` by killing the runner?
    @Test(.timeLimit(.minutes(1))) func proofSleepsPastItsTimeLimit() {
        Thread.sleep(forTimeInterval: 400)
    }

    /// Sends the test runner SIGTERM while it is in flight, as the failing base run saw.
    @Test func proofTermsTheRunnerWhileInFlight() {
        Thread.sleep(forTimeInterval: 150)
        kill(getpid(), SIGTERM)
        Thread.sleep(forTimeInterval: 60)
    }
}
#endif

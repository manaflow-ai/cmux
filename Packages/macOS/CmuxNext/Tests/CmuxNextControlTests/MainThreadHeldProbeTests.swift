import Foundation
import Testing

/// Throwaway: one second in, when the other tests' requests are on their way, holds the main thread without a break.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CMUX_PROBE_HOLD"] != nil)) struct MainThreadHeldProbeTests {
    @Test func aTestHoldsTheMainThread() async throws {
        try await Task.sleep(for: .seconds(1))
        await MainActor.run {
            let began = ContinuousClock.now
            Thread.sleep(forTimeInterval: Double(ProcessInfo.processInfo.environment["CMUX_PROBE_HOLD"] ?? "0") ?? 0)
            print("PROBE held the main thread for \(ContinuousClock.now - began)")
        }
    }
}

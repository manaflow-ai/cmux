import Foundation
#if canImport(os)
import os
#endif
#if canImport(Network)
import Network
#endif

// Reads Low Data Mode and Low Power Mode when a send is about to start. No monitor stays running:
// a path monitor lives only for the first answer, a second at most.
extension TelemetryConditions {
    /// Low Data Mode and Low Power Mode now.
    public static func current() async -> TelemetryConditions {
        #if canImport(Network)
        let constrained = await Self.firstPath()?.isConstrained ?? false
        #else
        let constrained = false
        #endif
        #if canImport(Darwin)
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        #else
        let lowPower = false // swift-corelibs-foundation has no Low Power Mode.
        #endif
        return TelemetryConditions(isConstrained: constrained, isLowPower: lowPower)
    }

    #if canImport(Network)
    private static func firstPath() async -> NWPath? {
        let monitor = NWPathMonitor()
        // lint:allow lock - guards the one-shot resume of the continuation below; never held across a suspension.
        let resumed = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<NWPath?, Never>) in
            @Sendable func finish(_ path: NWPath?) {
                let first = resumed.withLock { done in
                    defer { done = true }
                    return !done
                }
                guard first else { return }
                monitor.cancel()
                continuation.resume(returning: path)
            }
            monitor.pathUpdateHandler = { finish($0) }
            let queue = DispatchQueue(label: "dev.cmux.mobile.telemetry.path")
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1) { finish(nil) }
        }
    }
    #endif
}

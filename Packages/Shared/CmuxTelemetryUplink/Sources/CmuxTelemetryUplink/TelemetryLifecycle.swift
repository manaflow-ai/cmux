#if canImport(UIKit)
import Foundation
import UIKit
import os

extension TelemetryUplink {
    /// Follows the app in front or not from UIKit, seeded with its state now. Coming to the front reads
    /// the remote dial and sends; going to the background holds one short background task (no new
    /// background mode) to finish writing and sending. Safe to call twice: the second call does nothing.
    @MainActor
    public func followApplicationState() {
        guard TelemetryLifecycleClaim.claim(self) else { return }
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [self] _ in
            becameActive()
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [self] _ in
            MainActor.assumeIsolated { holdBackgroundTask { await self.enteredBackground() } }
        }
        if UIApplication.shared.applicationState == .active { becameActive() }
    }

    /// Runs `work` under a background task that ends when it does, or when the system says time is up
    /// (then the work is cancelled; what it did not send waits in the outbox file).
    @MainActor
    private func holdBackgroundTask(_ work: @escaping @Sendable () async -> Void) {
        struct Hold { var identifier = UIBackgroundTaskIdentifier.invalid; var task: Task<Void, Never>? }
        // lint:allow lock - one hand-off between the expiry handler and the task's end; never held across a suspension.
        let hold = OSAllocatedUnfairLock(initialState: Hold())
        let end: @Sendable () -> Void = {
            let identifier = hold.withLock { hold in
                defer { hold.identifier = .invalid }
                return hold.identifier
            }
            guard identifier != .invalid else { return }
            Task { @MainActor in UIApplication.shared.endBackgroundTask(identifier) }
        }
        let identifier = UIApplication.shared.beginBackgroundTask(withName: "dev.cmux.mobile.telemetry.flush") {
            hold.withLock { $0.task }?.cancel()
            end()
        }
        // task-owner: one flush under the background task; ends the task when it returns.
        let task = Task {
            await work()
            end()
        }
        hold.withLock { hold in
            hold.identifier = identifier
            hold.task = task
        }
    }
}

/// ``TelemetryUplink/followApplicationState()`` registers once per uplink.
private enum TelemetryLifecycleClaim {
    // lint:allow lock - a set of uplinks already followed; touched only on the main actor, never I/O.
    private static let followed = OSAllocatedUnfairLock(initialState: Set<ObjectIdentifier>())

    static func claim(_ uplink: TelemetryUplink) -> Bool {
        followed.withLock { $0.insert(ObjectIdentifier(uplink)).inserted }
    }
}
#endif

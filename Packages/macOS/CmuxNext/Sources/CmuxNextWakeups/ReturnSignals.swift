public import AppKit

/// The moments a person comes back to this Mac: the app became active, or
/// the Mac woke from sleep. A Mac that sleeps with cmux frontmost wakes with
/// no activation, so a reconnect that listens to only one misses the other.
public enum ReturnSignal: Sendable, Equatable {
    case appActivated
    case systemWake
}

/// Both return notifications as one stream. Each caller iterates its own
/// stream inside a task it owns; cancelling that task ends the observation.
public enum ReturnSignals {
    @MainActor
    public static func stream() -> AsyncStream<ReturnSignal> {
        AsyncStream { continuation in
            let activated = Task { @MainActor in
                for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                    continuation.yield(.appActivated)
                }
            }
            let woke = Task { @MainActor in
                for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                    continuation.yield(.systemWake)
                }
            }
            continuation.onTermination = { _ in
                activated.cancel()
                woke.cancel()
            }
        }
    }
}

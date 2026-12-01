public import AppKit

/// The moments a person comes back to this Mac: the app became active, or
/// the Mac woke from sleep. A Mac that sleeps with cmux frontmost wakes with
/// no activation, so a reconnect that listens to only one misses the other.
public enum ReturnSignal: Sendable, Equatable {
    case appActivated
    case systemWake

    /// One task per signal, each calling `body` on the main actor until the
    /// tasks are cancelled.
    @MainActor
    public static func observe(_ body: @escaping @MainActor (ReturnSignal) -> Void) -> [Task<Void, Never>] {
        [
            Task { @MainActor in
                for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                    body(.appActivated)
                }
            },
            Task { @MainActor in
                for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                    body(.systemWake)
                }
            },
        ]
    }
}

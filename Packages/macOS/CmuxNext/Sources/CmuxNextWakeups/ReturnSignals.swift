public import AppKit

/// The moments a person comes back to this Mac: the app became active, or
/// the Mac woke from sleep. A Mac that sleeps with cmux frontmost wakes with
/// no activation, so a reconnect that listens to only one misses the other.
public enum ReturnSignal: Sendable, Equatable {
    case appActivated
    case systemWake
}

/// Observes both system notifications once per app and calls each subscriber.
@MainActor
public final class ReturnSignals {
    public static let shared = ReturnSignals()

    private var subscribers: [UInt64: (ReturnSignal) -> Void] = [:]
    private var nextID: UInt64 = 0
    private var observers: [NSObjectProtocol] = []

    /// Calls `body` on every return until the returned token is cancelled.
    public func subscribe(_ body: @escaping @MainActor (ReturnSignal) -> Void) -> ReturnSignalsToken {
        startIfNeeded()
        nextID += 1
        let id = nextID
        subscribers[id] = body
        return ReturnSignalsToken { [weak self] in self?.subscribers[id] = nil }
    }

    private func startIfNeeded() {
        guard observers.isEmpty else { return }
        let pairs: [(NotificationCenter, Notification.Name, ReturnSignal)] = [
            (.default, NSApplication.didBecomeActiveNotification, .appActivated),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification, .systemWake),
        ]
        observers = pairs.map { center, name, signal in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ReturnSignals.shared.send(signal) }
            }
        }
    }

    private func send(_ signal: ReturnSignal) {
        for body in subscribers.values { body(signal) }
    }
}

/// Ends a ``ReturnSignals`` subscription.
@MainActor
public final class ReturnSignalsToken {
    private var cancelAction: (() -> Void)?

    init(_ cancel: @escaping () -> Void) { cancelAction = cancel }

    public func cancel() {
        cancelAction?()
        cancelAction = nil
    }
}

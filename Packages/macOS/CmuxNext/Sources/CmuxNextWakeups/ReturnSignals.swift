public import AppKit
#if canImport(Network)
import Network
#endif

/// The moments a dropped link is worth trying again: the app became active,
/// the Mac woke from sleep, or the network came back or moved to another
/// interface. A Mac that sleeps with cmux frontmost wakes with no activation,
/// and a Wi-Fi that returns while cmux is frontmost brings neither, so a
/// reconnect that listens to one misses the others.
public enum ReturnSignal: Sendable, Equatable {
    case appActivated
    case systemWake
    case networkChanged
}

/// Where a service gets its return signals: ``ReturnSignals/stream()`` in the app, a test's own stream in tests.
public typealias ReturnSource = @MainActor () -> AsyncStream<ReturnSignal>

/// All return signals as one stream. Each caller iterates its own
/// stream inside a task it owns; cancelling that task ends the observation.
public enum ReturnSignals {
    @MainActor
    public static func stream() -> AsyncStream<ReturnSignal> {
        // Keeps the newest 3 signals of any kind. The reader acts on each at once, so it only falls behind while the main actor is busy.
        AsyncStream(bufferingPolicy: .bufferingNewest(3)) { continuation in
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
            let network = Task { @MainActor in
                #if canImport(Network)
                // The first path is the state at subscription, not a change.
                var last: NetworkReach?
                for await path in NWPathMonitor() {
                    let reach = NetworkReach(path)
                    if let last, reach != last, reach.usable { continuation.yield(.networkChanged) }
                    last = reach
                }
                #endif
            }
            continuation.onTermination = { _ in
                activated.cancel()
                woke.cancel()
                network.cancel()
            }
        }
    }
}

#if canImport(Network)
/// What a reconnect cares about in a network path: usable or not, and over
/// which interfaces (Wi-Fi to Ethernet, a VPN coming up).
struct NetworkReach: Equatable {
    let usable: Bool
    let interfaces: [String]

    init(usable: Bool, interfaces: [String]) {
        self.usable = usable
        self.interfaces = interfaces
    }

    init(_ path: NWPath) {
        self.init(usable: path.status == .satisfied, interfaces: path.availableInterfaces.map(\.name).sorted())
    }
}
#endif

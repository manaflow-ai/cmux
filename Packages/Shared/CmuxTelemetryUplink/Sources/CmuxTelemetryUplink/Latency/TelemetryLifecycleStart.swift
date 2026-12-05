import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Network)
import Network
#endif

/// Connects the process's ``ForegroundClock`` and ``LatencyRecorder`` to the system: whether the
/// app is in front (UIKit's own notifications, so no scene observer has to reach it) and which
/// network the phone is on (one `NWPathMonitor`, whose callbacks the system delivers only while
/// the app runs). Call ``start()`` once, from the app's process; tests drive the clock directly.
public struct TelemetryLifecycle {
    public init() {}
    private static let started = OSStartOnce()

    /// Starts following the app's state and network. Safe to call again.
    @MainActor
    public static func start() {
        guard started.claim() else { return }
        #if canImport(UIKit)
        let center = NotificationCenter.default
        let clock = ForegroundClock.shared
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            clock.enterForeground()
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            clock.enterBackground()
        }
        // A launch the system made for a push or a background fetch starts in the background.
        if UIApplication.shared.applicationState == .background { clock.enterBackground() }
        #endif
        #if canImport(Network)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            LatencyRecorder.shared.network = network(of: path)
        }
        monitor.start(queue: DispatchQueue(label: "dev.cmux.mobile.telemetry-network"))
        #endif
    }

    #if canImport(Network)
    /// The kind of network a path uses: `none` when it is not usable.
    static func network(of path: NWPath) -> LatencyRecorder.Network {
        guard path.status == .satisfied else { return .none }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        return .other
    }
    #endif
}

/// Claims once.
private final class OSStartOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

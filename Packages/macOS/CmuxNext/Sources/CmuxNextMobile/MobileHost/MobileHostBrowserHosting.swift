public import CmuxNextCompat
import Foundation

public typealias MobileHostBrowserHosting = CmuxNextCompat.MobileHostBrowserHosting

/// Starts frame sources for the simulators the phone streams (hostd's `surface`
/// service, cmux-next-ios/verify/simulator-surface.md): one per phone tab of this
/// Mac, on loopback, each speaking `sf/1` with its own secret.
public protocol MobileHostSurfaceHosting: Sendable {
    /// Starts the source of phone tab `tab` (`s<surface>`) and returns where it
    /// listens and its per-launch secret. Throws when `tab` is not a phone tab of
    /// this Mac showing a booted simulator. `onExit` runs once when it ends.
    func start(tab: String, onExit: @escaping @Sendable () -> Void) async throws -> (port: UInt16, secret: String)
    /// Stops the source of `tab`.
    func stop(tab: String) async
    /// Stops every source (hostd restarted or stopped).
    func stopAll() async
    /// Whether phone tabs' simulators stream too (SimulatorKit loads); false: Cloud desktops only,
    /// and hostd neither says `surface-stream-v1` nor asks for an `s<surface>` tab.
    var streamsSimulators: Bool { get }
}

/// ``MobileHostSurfaceHosting`` from three closures, so the app can hand hostd its simulator
/// sources (CmuxNextPhone) without this package depending on them.
public struct MobileHostSurfaceClosures: MobileHostSurfaceHosting {
    private let startSource: @Sendable (String, @escaping @Sendable () -> Void) async throws -> (port: UInt16, secret: String)
    private let stopSource: @Sendable (String) async -> Void
    private let stopSources: @Sendable () async -> Void
    public let streamsSimulators: Bool

    public init(start: @escaping @Sendable (String, @escaping @Sendable () -> Void) async throws -> (port: UInt16, secret: String),
                stop: @escaping @Sendable (String) async -> Void, stopAll: @escaping @Sendable () async -> Void,
                streamsSimulators: Bool = true) {
        self.streamsSimulators = streamsSimulators
        startSource = start
        stopSource = stop
        stopSources = stopAll
    }

    public func start(tab: String, onExit: @escaping @Sendable () -> Void) async throws -> (port: UInt16, secret: String) {
        try await startSource(tab, onExit)
    }

    public func stop(tab: String) async { await stopSource(tab) }
    public func stopAll() async { await stopSources() }
}

public import Foundation
import os

/// The phone's streamed simulator tabs (cmux-next-ios/verify/simulator-surface.md): one
/// ``SimulatorSurfaceServer`` per phone tab (`s<surface>`), started and stopped at hostd's
/// request. `device` names the phone a daemon surface's phone tab shows now (nil when the
/// surface is not an open phone tab of this app's daemon); the app supplies it from its store.
@MainActor
public final class SimulatorSurfaceSources {
    public enum Failure: Error, CustomStringConvertible {
        case notPhoneTab, noPhone

        public var description: String {
            switch self {
            case .notPhoneTab: "That tab is not a phone tab on this Mac."
            case .noPhone: "No simulator is booted on this Mac. Boot one in the Mac's phone tab."
            }
        }
    }

    private let phones: PhoneService
    private let device: @MainActor (UInt64) -> PhoneDeviceID??
    private var servers: [String: SimulatorSurfaceServer] = [:]
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.surface")

    public init(phones: PhoneService, device: @escaping @MainActor (UInt64) -> PhoneDeviceID??) {
        self.phones = phones
        self.device = device
    }

    /// Whether this Mac may stream simulators: a SimulatorKit host and a selected Xcode. Loading
    /// SimulatorKit waits for the first stream, so launch never pays for it.
    public static func available(_ phones: PhoneService) -> Bool {
        phones.live != nil && FileManager.default.fileExists(atPath: SimulatorKitHID.selectedDeveloperDirectory())
    }

    /// `s<surface>` as a daemon surface number.
    public static func surface(of tab: String) -> UInt64? {
        guard tab.hasPrefix("s"), let raw = UInt64(tab.dropFirst()), String(raw) == tab.dropFirst() else { return nil }
        return raw
    }

    /// The Mac's first booted simulator, listing the phones first when nothing has yet.
    static func bootedSimulator(_ phones: PhoneService) async -> PhoneDeviceID? {
        let listed = phones.devices.isEmpty ? ((try? await phones.reload()) ?? []) : phones.devices
        return listed.first { $0.mode == .simulator && $0.state.isReady }?.id
    }

    public func start(tab: String, onExit: @escaping @Sendable () -> Void) async throws -> (port: UInt16, secret: String) {
        guard let surface = Self.surface(of: tab), let shown = device(surface) else { throw Failure.notPhoneTab }
        // A phone tab with no phone yet (one a phone opened, before any Mac window showed it)
        // shows the Mac's default phone, as the Mac's own new phone tab does.
        let id: PhoneDeviceID
        if let named = shown {
            id = named
        } else if let fallback = await Self.bootedSimulator(phones) {
            // The first booted simulator, not `defaultDevice()`: that is a recording's phone first, which may be
            // a real iPhone or an Android phone while a simulator is booted.
            id = fallback
        } else {
            throw Failure.noPhone
        }
        servers.removeValue(forKey: tab)?.stop()
        let server = SimulatorSurfaceServer(service: phones, device: id)
        // The tab closed or now shows another phone: the source stops (and hostd hears surface_gone).
        // A tab that still names no phone keeps the default it got.
        let device = device
        server.stillShown = { device(surface) == .some(id) || device(surface) == .some(nil) }
        server.onEnd = { [weak self, weak server] in
            if let server, self?.servers[tab] === server { self?.servers[tab] = nil }
            onExit()
        }
        let port = try await server.start()
        // The source can stop while it starts (its tab closed): never keep a dead one.
        guard server.isRunning else { throw Failure.notPhoneTab }
        servers[tab] = server
        logger.info("surface source for \(tab, privacy: .public) streams \(id.description, privacy: .public) on port \(port, privacy: .public)")
        return (port, server.secret)
    }

    public func stop(tab: String) {
        servers.removeValue(forKey: tab)?.stop()
    }

    public func stopAll() {
        let all = servers.values
        servers = [:]
        for server in all { server.stop() }
    }
}

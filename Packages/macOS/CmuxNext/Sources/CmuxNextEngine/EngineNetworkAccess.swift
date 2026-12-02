import CmuxNextCompat
import Darwin
public import Foundation
import Network
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine-network")

/// The engine's report of its private-network listeners (`networkListeners` on the control
/// descriptor; `engine/apps/server/src/cmux/networkListeners.ts`).
public nonisolated struct EngineNetworkListeners: Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// An RFC 1918 address of a LAN interface.
        case lan
        /// A 100.64/10 address of a Tailscale interface.
        case tailnet
    }

    public struct Listener: Sendable, Equatable {
        public var host: String
        public var kind: Kind
    }

    public struct Failure: Sendable, Equatable {
        public var host: String
        public var kind: Kind
        /// The bind error (`EADDRINUSE`, `EADDRNOTAVAIL`, ...).
        public var code: String
    }

    public var port: UInt16
    public var listening: [Listener]
    public var failed: [Failure]

    /// The report in a control message object, nil when it is malformed.
    init?(object: [String: Any]) {
        guard let port = (object["port"] as? NSNumber)?.intValue, (1...65535).contains(port),
              let listening = object["listening"] as? [[String: Any]],
              let failed = object["failed"] as? [[String: Any]] else { return nil }
        self.port = UInt16(port)
        self.listening = listening.compactMap { entry in
            guard let host = entry["host"] as? String, let kind = (entry["kind"] as? String).flatMap(Kind.init) else { return nil }
            return Listener(host: host, kind: kind)
        }
        self.failed = failed.compactMap { entry in
            guard let host = entry["host"] as? String, let kind = (entry["kind"] as? String).flatMap(Kind.init),
                  let code = entry["code"] as? String else { return nil }
            return Failure(host: host, kind: kind, code: code)
        }
    }
}

/// The person's network access choice for one build, kept in that build's engine state folder
/// (`<state>/network-access.json`, mode 0600), so a dev tag never shares NIGHTLY's choice or port.
/// Off when the file is missing or unreadable.
nonisolated struct EngineNetworkSettings: Sendable, Equatable, Codable {
    var enabled = false
    /// The port of the private-network listeners, picked by the kernel the first time network
    /// access is turned on and kept, so a paired phone finds this Mac at the same address next time.
    var port: UInt16?

    static let fileName = "network-access.json"

    /// The port the engine listens on beyond loopback, nil when network access is off.
    var listenPort: UInt16? { enabled ? port : nil }

    static func load(stateDirectory: URL) -> EngineNetworkSettings {
        let url = stateDirectory.appendingPathComponent(fileName, isDirectory: false)
        guard let data = try? Data(blockingContentsOf: url),
              let settings = try? JSONDecoder().decode(EngineNetworkSettings.self, from: data) else { return EngineNetworkSettings() }
        return settings
    }

    func save(stateDirectory: URL) throws {
        try FileManager.checked.createDirectory(at: stateDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = stateDirectory.appendingPathComponent(Self.fileName, isDirectory: false)
        let data = try JSONEncoder().encode(self)
        try data.blockingWrite(to: url, options: [.atomic])
        try FileManager.checked.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// A TCP port no socket of this Mac uses now: bind 0.0.0.0:0 and read the port the kernel gave.
    static func freePort() throws -> UInt16 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw EngineNetworkAccessError.system("socket: \(String(cString: strerror(errno)))") }
        defer { Darwin.close(socket) }
        // Never connected or written; no SIGPIPE either way.
        var noSignal: Int32 = 1
        _ = setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw EngineNetworkAccessError.system("bind: \(String(cString: strerror(errno)))") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard named == 0, port != 0 else { throw EngineNetworkAccessError.system("no free port") }
        return port
    }
}

/// Why a network access change failed, in words the Settings page shows.
public nonisolated enum EngineNetworkAccessError: LocalizedError, Sendable, Equatable {
    /// This Mac has no LAN or tailnet address to listen on.
    case noPrivateAddress
    /// Another app holds the port on every address, even after a new port was picked.
    case portInUse(UInt16)
    /// Another change is still running.
    case busy
    /// This Mac's managed policy does not let the engine accept remote clients.
    case refusedByPolicy
    /// Network access was turned off while it was being turned on.
    case superseded
    /// The person did not confirm turning network access on.
    case notConfirmed
    /// The page asked for something this app does not do.
    case unsupported(String)
    case system(String)

    public var errorDescription: String? {
        switch self {
        case .noPrivateAddress:
            "This Mac has no local network or Tailscale address. Join a network, then turn network access on again."
        case .portInUse(let port):
            "Another app is using port \(port). Turn network access on again to pick another port."
        case .busy:
            "Network access is still changing. Try again in a moment."
        case .refusedByPolicy:
            "This Mac's policy does not allow network access. It stays off."
        case .superseded:
            "Network access was turned off."
        case .notConfirmed:
            "Network access stays off."
        case .unsupported(let what):
            "\(what) is not available in this build."
        case .system(let why):
            "Network access failed: \(why)"
        }
    }
}

/// Network access for the engine: the Settings > Connections > Network access switch of the
/// engine page (`engine/apps/web/src/cmux/networkAccessBridge.ts`), answered by ``EngineBridge``.
///
/// Off by default. On, the engine keeps its loopback listener and also listens on one port (kernel
/// picked once per build, then kept) on each private IPv4 address of this Mac: RFC 1918 addresses of
/// LAN interfaces and the Tailscale address. It never binds a wildcard or public address. Every
/// remote client still pairs through the engine's one-time pairing link; nothing changes the
/// engine's authentication. Turning it on or off restarts the engine (the page says so); off
/// closes every listener and remote connection at once and revokes no paired device. A network
/// change (``NWPathMonitor``) makes the engine read its addresses again without a restart.
public actor EngineNetworkAccess {
    private let sidecar: EngineSidecar
    /// True while a change to on runs; a second "on" is refused, an "off" always runs.
    private var turningOn = false
    /// Counts changes; a change to on stops at its next step once a later change (off) started.
    private var changeGeneration = 0
    /// Follows network changes for the app's life; a run without network access ignores them.
    private nonisolated let monitor: NWPathMonitor

    public init(sidecar: EngineSidecar) {
        self.sidecar = sidecar
        monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in
            // task-owner: one hop onto the sidecar actor per path update; it only sends SIGHUP
            Task { await sidecar.refreshNetworkListeners() }
        }
        monitor.start(queue: DispatchQueue(label: "com.cmuxterm.next.engine-network", qos: .utility))
    }

    deinit {
        monitor.cancel()
    }

    // MARK: - Page calls

    /// Answers one `host` call of the engine page as JSON, or throws the message the page shows.
    func call(method: String, params encoded: Data?) async throws -> Data {
        let params = encoded.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        switch method {
        case "networkAccess.getState":
            return try Self.json(await stateObject())
        case "networkAccess.getEndpoints":
            return try Self.json(await endpointObjects())
        case "networkAccess.setMode":
            switch params?["mode"] as? String {
            case "network-accessible": try await setEnabled(true)
            case "local-only": try await setEnabled(false)
            default: throw EngineNetworkAccessError.unsupported("That network mode")
            }
            return try Self.json(await stateObject())
        case "networkAccess.setTailscaleServe":
            // Tailscale is reached through the tailnet address; Tailscale Serve (HTTPS on the
            // MagicDNS name) changes this Mac's Tailscale configuration for every build, so this
            // build does not offer it. The page shows no switch for it (no MagicDNS endpoint).
            if (params?["enabled"] as? Bool) == false { return try Self.json(await stateObject()) }
            throw EngineNetworkAccessError.unsupported("Tailscale HTTPS")
        default:
            throw EngineNetworkAccessError.unsupported(method)
        }
    }

    // MARK: - Changes

    private func setEnabled(_ enabled: Bool) async throws {
        enabled ? try await turnOn() : try await turnOff()
    }

    /// Off: save it, then restart until the running engine listens on loopback only. It never waits
    /// for an "on" in flight (that one stops at its next step), so the listeners close at once.
    private func turnOff() async throws {
        changeGeneration += 1
        var settings = EngineNetworkSettings.load(stateDirectory: sidecar.stateDirectory)
        settings.enabled = false
        try save(settings)
        logger.info("network access off")
        // An "on" in flight may have started its engine with the old setting: restart again then.
        for _ in 0..<3 {
            guard await sidecar.runningNetworkListenPort != nil else { return }
            do {
                _ = try await sidecar.restart()
            } catch {
                // A stopped or failed engine listens nowhere, which is what off asks for.
                await sidecar.stop()
                return
            }
        }
    }

    private func turnOn() async throws {
        guard !turningOn else { throw EngineNetworkAccessError.busy }
        turningOn = true
        defer { turningOn = false }
        changeGeneration += 1
        let mine = changeGeneration
        var settings = EngineNetworkSettings.load(stateDirectory: sidecar.stateDirectory)
        if settings.enabled, await sidecar.runningNetworkListenPort != nil { return }
        settings.enabled = true
        if settings.port == nil { settings.port = try EngineNetworkSettings.freePort() }
        try save(settings)
        logger.info("network access on port=\(settings.port ?? 0, privacy: .public)")

        var report = try await restartReporting(change: mine)
        if let first = report, first.listening.isEmpty, first.failed.contains(where: { $0.code == "EADDRINUSE" }) {
            // Another app took the kept port: pick a new one (a paired phone must pair again).
            settings.port = try EngineNetworkSettings.freePort()
            try save(settings)
            report = try await restartReporting(change: mine)
        }
        if let report, !report.listening.isEmpty { return }
        // Nothing listens beyond loopback, or no report came: turn it off rather than claim it is on.
        let inUse = report?.failed.contains { $0.code == "EADDRINUSE" } ?? false
        try await turnOff()
        if report == nil { throw EngineNetworkAccessError.system("the engine did not report where it listens") }
        throw inUse ? EngineNetworkAccessError.portInUse(settings.port ?? 0) : EngineNetworkAccessError.noPrivateAddress
    }

    /// Restarts the engine with the saved setting and returns its first listener report (nil: none
    /// in time). A refused or failed start turns network access off again, so the next launch works.
    private func restartReporting(change: Int) async throws -> EngineNetworkListeners? {
        guard changeGeneration == change else { throw EngineNetworkAccessError.superseded }
        do {
            _ = try await sidecar.restart()
        } catch {
            guard changeGeneration == change else { throw EngineNetworkAccessError.superseded }
            try await turnOff()
            if case EngineLaunchFailure.refused(.exited(77), _) = error { throw EngineNetworkAccessError.refusedByPolicy }
            throw EngineNetworkAccessError.system(String(describing: error))
        }
        guard changeGeneration == change else { throw EngineNetworkAccessError.superseded }
        let report = try await sidecar.networkListeners().listeners
        guard changeGeneration == change else { throw EngineNetworkAccessError.superseded }
        return report
    }

    private func save(_ settings: EngineNetworkSettings) throws {
        do {
            try settings.save(stateDirectory: sidecar.stateDirectory)
        } catch {
            throw EngineNetworkAccessError.system(error.localizedDescription)
        }
    }

    // MARK: - Page values

    /// `DesktopServerExposureState` (engine `packages/contracts/src/ipc.ts`).
    private func stateObject() async throws -> [String: Any] {
        let enabled = EngineNetworkSettings.load(stateDirectory: sidecar.stateDirectory).enabled
        var object: [String: Any] = [
            "mode": enabled ? "network-accessible" : "local-only",
            "endpointUrl": NSNull(),
            "advertisedHost": NSNull(),
            "tailscaleServeEnabled": false,
            "tailscaleServePort": 443,
        ]
        guard enabled else { return object }
        // The page reads the state when Settings opens: a good moment to catch a missed network change.
        await sidecar.refreshNetworkListeners()
        let (requestedPort, listeners) = try await sidecar.networkListeners()
        // The running engine is what counts: a run started before the setting changed listens on loopback only.
        guard requestedPort != nil else { return object.merging(["mode": "local-only"]) { $1 } }
        if let listeners, let first = listeners.listening.first(where: { $0.kind == .lan }) ?? listeners.listening.first {
            object["endpointUrl"] = Self.baseURL(host: first.host, port: listeners.port, trailingSlash: false)
            object["advertisedHost"] = first.host
        }
        return object
    }

    /// `AdvertisedEndpoint[]` (engine `packages/contracts/src/remoteAccess.ts`): one per listener,
    /// and an unavailable one per address that could not be bound.
    private func endpointObjects() async throws -> [[String: Any]] {
        guard EngineNetworkSettings.load(stateDirectory: sidecar.stateDirectory).enabled else { return [] }
        let (_, report) = try await sidecar.networkListeners()
        guard let report else { return [] }
        var endpoints: [[String: Any]] = []
        var defaultTaken = false
        for listener in report.listening {
            let isDefault = listener.kind == .lan && !defaultTaken
            if isDefault { defaultTaken = true }
            endpoints.append(Self.endpoint(host: listener.host, kind: listener.kind, port: report.port,
                                           available: true, isDefault: isDefault, note: nil))
        }
        for failure in report.failed {
            endpoints.append(Self.endpoint(host: failure.host, kind: failure.kind, port: report.port, available: false,
                                           isDefault: false, note: "Not listening here: \(failure.code)."))
        }
        return endpoints
    }

    private static func endpoint(host: String, kind: EngineNetworkListeners.Kind, port: UInt16, available: Bool,
                                 isDefault: Bool, note: String?) -> [String: Any] {
        let http = baseURL(host: host, port: port, trailingSlash: true)
        let ws = "ws://\(host):\(port)/"
        var object: [String: Any] = [
            "httpBaseUrl": http,
            "wsBaseUrl": ws,
            "compatibility": ["hostedHttpsApp": "mixed-content-blocked", "desktopApp": "compatible"],
            "status": available ? "available" : "unavailable",
        ]
        switch kind {
        case .lan:
            object["id"] = "desktop-lan:\(http)"
            object["label"] = "Local network"
            object["provider"] = ["id": "desktop-core", "label": "Desktop", "kind": "core", "isAddon": false] as [String: Any]
            object["reachability"] = "lan"
            object["source"] = "desktop-core"
            object["description"] = note ?? "Reachable from devices on the same network."
        case .tailnet:
            object["id"] = "tailscale-ip:\(http)"
            object["label"] = "Tailscale IP"
            object["provider"] = ["id": "tailscale", "label": "Tailscale", "kind": "private-network", "isAddon": true] as [String: Any]
            object["reachability"] = "private-network"
            object["source"] = "desktop-addon"
            object["description"] = note ?? "Reachable from devices on the same tailnet."
        }
        if isDefault { object["isDefault"] = true }
        return object
    }

    private static func baseURL(host: String, port: UInt16, trailingSlash: Bool) -> String {
        "http://\(host):\(port)\(trailingSlash ? "/" : "")"
    }

    private static func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
    }
}

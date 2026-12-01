public import Foundation
import Darwin

/// Resolves the bundled `agent-server` launcher script, isolated per-build state
/// directory, telemetry consent environment, and LAN/Tailscale host address for
/// pairing mobile devices.
public nonisolated struct AgentServerEnvironment: Equatable, Sendable {
    /// Debug override pointing to a directory containing `run-server.sh`.
    public static let overrideDirectoryEnvKey = "CMUX_AGENT_SERVER_DIR"
    /// Passed to `run-server.sh` so the server isolates its database and state per build.
    public static let homeEnvKey = "CMUX_AGENT_SERVER_HOME"
    /// Passed to `run-server.sh` (`1` or `0`) from cmux's telemetry consent setting.
    public static let telemetryEnvKey = "CMUX_TELEMETRY_ENABLED"

    /// Path to `run-server.sh` inside the app bundle or `CMUX_AGENT_SERVER_DIR`.
    public let launcherScript: URL
    /// Per-build isolated state home:
    /// `~/Library/Application Support/cmux-next/<bundle-id>/agent-server`.
    public let stateHome: URL
    /// Whether cmux telemetry is enabled for the child server.
    public let telemetryEnabled: Bool

    public init(launcherScript: URL, stateHome: URL, telemetryEnabled: Bool = false) {
        self.launcherScript = launcherScript
        self.stateHome = stateHome
        self.telemetryEnabled = telemetryEnabled
    }

    /// Log file path inside the isolated state home.
    public var logFile: URL {
        stateHome.appendingPathComponent("agent-server.log", isDirectory: false)
    }

    /// Resolves the live environment for the current cmux bundle.
    ///
    /// Tagged DEV builds carry distinct bundle identifiers, so their state homes
    /// under `~/Library/Application Support/cmux-next/<bundle-id>/agent-server`
    /// never collide with nightly or stable installs.
    public static func resolve(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        telemetryEnabled: Bool = false
    ) -> AgentServerEnvironment? {
        guard let launcher = resolveLauncherScript(bundle: bundle, environment: environment) else {
            return nil
        }
        let stateHome = resolveStateHome(bundle: bundle, environment: environment)
        return AgentServerEnvironment(
            launcherScript: launcher,
            stateHome: stateHome,
            telemetryEnabled: telemetryEnabled
        )
    }

    /// Resolves `run-server.sh` from `CMUX_AGENT_SERVER_DIR` first, then
    /// `Contents/Resources/agent-server/run-server.sh`.
    public static func resolveLauncherScript(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let fm = FileManager.default
        if let overrideDir = environment[overrideDirectoryEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideDir.isEmpty {
            let candidate = URL(fileURLWithPath: overrideDir, isDirectory: true)
                .appendingPathComponent("run-server.sh", isDirectory: false)
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        if let resourceURL = bundle.resourceURL {
            let bundled = resourceURL
                .appendingPathComponent("agent-server", isDirectory: true)
                .appendingPathComponent("run-server.sh", isDirectory: false)
            if fm.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        }
        return nil
    }

    /// Per-build isolated state directory:
    /// `~/Library/Application Support/cmux-next/<bundle-id>/agent-server`.
    public static func resolveStateHome(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let explicit = environment[homeEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        let rawBundleID = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedBundleID = Self.sanitizeBundleIdentifier(
            (rawBundleID?.isEmpty == false ? rawBundleID! : "com.cmuxterm.app.next.dev")
        )
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("cmux-next", isDirectory: true)
            .appendingPathComponent(sanitizedBundleID, isDirectory: true)
            .appendingPathComponent("agent-server", isDirectory: true)
    }

    /// Picks the best reachable non-loopback IPv4 address for mobile pairing,
    /// preferring Tailscale (`100.64.0.0/10` on `utun*`) over LAN (`en0`/`en1`),
    /// and falling back to `127.0.0.1` when offline.
    public static func preferredReachableHost() -> String {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer else {
            return "127.0.0.1"
        }
        defer { freeifaddrs(ifaddrPointer) }

        var tailscaleIP: String?
        var lanPrimaryIP: String?
        var lanFallbackIP: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp, !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostBuffer)
            let name = String(cString: current.pointee.ifa_name)

            if isTailscaleCGNAT(ip) {
                if tailscaleIP == nil { tailscaleIP = ip }
            } else if isPrivateLAN(ip) {
                if name == "en0" || name == "en1" {
                    if lanPrimaryIP == nil { lanPrimaryIP = ip }
                } else if lanFallbackIP == nil {
                    lanFallbackIP = ip
                }
            }
        }

        return tailscaleIP ?? lanPrimaryIP ?? lanFallbackIP ?? "127.0.0.1"
    }

    private static func sanitizeBundleIdentifier(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let value = String(cleaned)
        return value.isEmpty ? "com.cmuxterm.app.next.dev" : value
    }

    private static func isTailscaleCGNAT(_ ip: String) -> Bool {
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        return octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127
    }

    private static func isPrivateLAN(_ ip: String) -> Bool {
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        if octets[0] == 10 { return true }
        if octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        return false
    }
}

import CryptoKit
public import Foundation

/// The one JSON line the app writes on the engine's descriptor 3 at launch (`--bootstrap-fd 3`): the
/// engine's desktop-mode bootstrap. Every key the engine reads is named once in ``Keys``, so a
/// rename on the engine side is one edit here.
public nonisolated struct EngineBootstrap: Sendable, Equatable {
    /// The engine's bootstrap keys and the constants of its desktop contract.
    public enum Keys {
        public static let mode = "mode"
        public static let noBrowser = "noBrowser"
        public static let port = "port"
        /// The engine's base folder. The engine also reads ``EngineEnvironment/home`` from its
        /// environment, so a rename of this key on the engine side still keeps it in the cmux folder.
        public static let home = "engineHome"
        public static let host = "host"
        public static let bootstrapToken = "desktopBootstrapToken"
        public static let bootstrapSecret = "desktopBootstrapSecret"
        public static let shellEnvironmentPrepared = "shellEnvironmentPrepared"
        public static let tailnetServeEnabled = "tailscaleServeEnabled"
        public static let tailnetServePort = "tailscaleServePort"
        /// cmux network access: the port of the engine's private-network listeners (absent: loopback only).
        public static let networkListenPort = "networkListenPort"
        public static let telemetryControlFd = "desktopTelemetryControlFd"
        public static let desktopAppUpdate = "desktopAppUpdate"

        /// The only mode the app launches.
        public static let desktopMode = "desktop"
        /// The descriptor the engine reads the bootstrap from.
        public static let bootstrapDescriptor: Int32 = 3
        /// The descriptor the engine writes its control messages to (`serverReady` first).
        public static let controlDescriptor: Int32 = 5
        /// The HMAC message prefix of the rotating desktop token (`<prefix>:<window>`).
        public static let tokenPrefix = "cmux-engine-desktop-bootstrap"
        /// How long one desktop token window lasts; the engine accepts the previous, current and next.
        public static let tokenWindow: TimeInterval = 12 * 60 * 60
    }

    public var port: UInt16
    public var home: URL
    public var host = "127.0.0.1"
    /// 32 random bytes as hex, fresh per launch; tokens are derived from it (``token(at:)``).
    public var secret: String
    /// Network access: the engine also listens on this port on each private address of this Mac
    /// (``EngineNetworkAccess``). Nil keeps it on loopback only.
    public var networkListenPort: UInt16?

    public init(port: UInt16, home: URL, host: String = "127.0.0.1", secret: String = EngineBootstrap.freshSecret(),
                networkListenPort: UInt16? = nil) {
        self.port = port
        self.home = home
        self.host = host
        self.secret = secret
        self.networkListenPort = networkListenPort
    }

    /// 32 random bytes from the system's generator, as lowercase hex.
    public static func freshSecret() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.hexString
    }

    /// The desktop token for `date`: HMAC-SHA256 of `<prefix>:<window>` keyed by the secret's UTF-8.
    public func token(at date: Date) -> String {
        Self.token(secret: secret, window: Int64((date.timeIntervalSince1970 / Keys.tokenWindow).rounded(.down)))
    }

    static func token(secret: String, window: Int64) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("\(Keys.tokenPrefix):\(window)".utf8), using: key)
        return Data(mac).hexString
    }

    /// The line itself, newline included.
    public func line(at date: Date) throws -> Data {
        var object: [String: Any] = [
            Keys.mode: Keys.desktopMode,
            Keys.noBrowser: true,
            Keys.port: Int(port),
            Keys.home: home.path,
            Keys.host: host,
            Keys.bootstrapToken: token(at: date),
            Keys.bootstrapSecret: secret,
            // The engine finds the login shell's PATH itself (the app gives it no snapshot yet).
            Keys.shellEnvironmentPrepared: false,
            Keys.tailnetServeEnabled: false,
            Keys.tailnetServePort: 443,
            Keys.telemetryControlFd: Int(Keys.controlDescriptor),
            Keys.desktopAppUpdate: false,
        ]
        if let networkListenPort { object[Keys.networkListenPort] = Int(networkListenPort) }
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }
}

/// The engine's environment keys this app sets or clears.
public nonisolated enum EngineEnvironment {
    /// "1" when the person allows cmux's analytics, else "0" (the engine sends nothing then).
    public static let telemetry = "CMUX_ENGINE_TELEMETRY"
    /// The engine's base folder (the same as the bootstrap's ``EngineBootstrap/Keys/home``).
    public static let home = "CMUX_ENGINE_HOME"
    /// Cleared: the bootstrap decides them, never an inherited value.
    public static let cleared = ["CMUX_ENGINE_PORT", "CMUX_ENGINE_MODE", "CMUX_ENGINE_HOST", "CMUX_ENGINE_NO_BROWSER",
                                 "CMUX_ENGINE_BOOTSTRAP_FD", "CMUX_ENGINE_DEV_AUTH_TOKEN", "NODE_OPTIONS"]

    /// The engine's environment: `base` without ``cleared``, with the home and the telemetry choice.
    public static func child(base: [String: String], home: URL, telemetry: Bool) -> [String: String] {
        var environment = base
        for key in cleared { environment.removeValue(forKey: key) }
        environment[Self.home] = home.path
        environment[Self.telemetry] = telemetry ? "1" : "0"
        if telemetry { environment.removeValue(forKey: "DO_NOT_TRACK") } else { environment["DO_NOT_TRACK"] = "1" }
        return environment
    }
}

extension Data {
    nonisolated var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

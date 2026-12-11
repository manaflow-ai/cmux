public import Foundation

extension TerminalEnvironment {
    /// The environment ssh and the bundled cmux-tui run with for SSH machines: the app's own process identity (HOME,
    /// USER, SSH_AUTH_SOCK for the user's agent) plus the login shell's PATH for ProxyCommand helpers. Never a token or key.
    @Sendable public static func ssh() async -> [String: String] {
        let base = ProcessInfo.processInfo.environment
        var env = await instance.shared(base: base)()
        for key in instance.daemonIdentityKeys { if let value = base[key] { env[key] = value } }
        return env
    }
}

extension DaemonLauncher {
    /// The bundled cmux-tui (`CMUX_NEXT_TUI_BIN`, else the app's own).
    public static func bundledBinary() throws -> URL {
        try resolveBinary(bundle: .main, environment: ProcessInfo.processInfo.environment)
    }
}

extension JSONValue {
    /// A session registry transport (an object of strings) as its fields; nil for any other value.
    public var stringFields: [String: String]? {
        guard case .object(let object) = self else { return nil }
        return object.compactMapValues { value in
            if case .string(let text) = value { return text }
            return nil
        }
    }

    /// The registry transport of an SSH machine: its route's `fields` and whether it connects at launch.
    public static func sshTransport(_ fields: [String: String], connect: Bool) -> JSONValue {
        .object(fields.mapValues(JSONValue.string).merging(["connect": .string(connect ? "true" : "false")]) { $1 })
    }
}

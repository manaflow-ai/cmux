public import Foundation
import CmuxNextCompat

/// Ghostty's `command`, `initial-command`, `env`, `input` and `wait-after-command` for a terminal the
/// daemon spawns, with Ghostty's semantics. Classic cmux had them because libghostty spawned the shell;
/// in cmux NEXT the launch rules resolve them (cmux-daemon-launch-core `ghostty_launch`, inside
/// `terminal_spawn_environment`) from the same config files the terminals draw with
/// (`GhosttyRuntime.loadedConfigFiles`, the imported classic-ghostty layer included).
///
/// The rules put the resolved program in the launch-only env key ``argvKey`` (the daemon runs it and
/// takes the key out) and the `input` bytes in ``inputKey``, which `DaemonConnection` takes out of a
/// creation and writes to the new terminal by its id once (``StartupInput``).
public struct GhosttyLaunch: Sendable, Equatable {
    /// The files of the applied Ghostty config, in load order.
    public var configFiles: [String]
    /// The first terminal this app creates in its launch: `initial-command` applies instead of `command`.
    public var first: Bool

    public init(configFiles: [String], first: Bool) {
        self.configFiles = configFiles
        self.first = first
    }

    /// The env key holding the resolved argv (a JSON array), read by the daemon.
    public static let argvKey = "CMUX_TUI_ARGV"
    /// The env key holding the `input` bytes (base64), taken out by `DaemonConnection`.
    public static let inputKey = "CMUX_TUI_STARTUP_INPUT"

    /// The launch as the rules read it (`ghostty_launch::Launch`).
    var json: [String: Any] { ["configFiles": configFiles, "first": first] }

    /// Hands out ``GhosttyLaunch/first`` once: the first terminal of a launch takes it.
    public final class FirstTerminal: Sendable {
        private let taken = Mutex(false)
        public init() {}

        /// True for the first call only.
        public func take() -> Bool {
            taken.withLock { was -> Bool in
                if was { return false }
                was = true
                return true
            }
        }
    }
}

/// The `input` bytes of a terminal being created, sent once by its id after the creation's reply
/// (`send {terminal_id}`), as Ghostty writes `input` to the pty after the spawn.
struct StartupInput: Sendable, Equatable {
    var terminalID: String
    var bytes: Data

    /// Takes ``GhosttyLaunch/inputKey`` out of `env`: the bytes for `terminal`, or nil when there are
    /// none or no terminal id to send them to (the key is removed either way).
    static func take(from env: inout [String: String]?, terminal: TerminalID?) -> StartupInput? {
        guard let encoded = env?.removeValue(forKey: GhosttyLaunch.inputKey) else { return nil }
        guard let terminal, let bytes = Data(base64Encoded: encoded), !bytes.isEmpty else { return nil }
        return StartupInput(terminalID: terminal.rawValue, bytes: bytes)
    }
}

/// A terminal-creating request whose env may carry ``GhosttyLaunch/inputKey``.
protocol StartupInputCarrying {
    /// This request without the input key, and the input it carried.
    func takingStartupInput() -> (request: Self, input: StartupInput?)
}

extension SpawnOptions {
    func takingStartupInput() -> (options: SpawnOptions, input: StartupInput?) {
        var options = self
        let input = StartupInput.take(from: &options.env, terminal: options.terminalID)
        return (options, input)
    }
}

extension NewTabRequest: StartupInputCarrying {
    func takingStartupInput() -> (request: Self, input: StartupInput?) {
        var request = self
        let taken = options.takingStartupInput()
        request.options = taken.options
        return (request, taken.input)
    }
}

extension SplitRequest: StartupInputCarrying {
    func takingStartupInput() -> (request: Self, input: StartupInput?) {
        var request = self
        let taken = options.takingStartupInput()
        request.options = taken.options
        return (request, taken.input)
    }
}

extension NewPaneRequest: StartupInputCarrying {
    func takingStartupInput() -> (request: Self, input: StartupInput?) {
        var request = self
        let taken = options.takingStartupInput()
        request.options = taken.options
        return (request, taken.input)
    }
}

extension NewScreenWithSpecRequest: StartupInputCarrying {
    func takingStartupInput() -> (request: Self, input: StartupInput?) {
        var request = self
        let taken = options.takingStartupInput()
        request.options = taken.options
        return (request, taken.input)
    }
}

extension NewRowRequest: StartupInputCarrying {
    func takingStartupInput() -> (request: Self, input: StartupInput?) {
        var request = self
        let taken = options.takingStartupInput()
        request.options = taken.options
        return (request, taken.input)
    }
}

extension NewColumnRequest: StartupInputCarrying {
    func takingStartupInput() -> (request: Self, input: StartupInput?) {
        var request = self
        let taken = options.takingStartupInput()
        request.options = taken.options
        return (request, taken.input)
    }
}

extension CreateTerminalRequest: StartupInputCarrying {
    func takingStartupInput() -> (request: Self, input: StartupInput?) {
        var request = self
        // A caller's own program gets no `input`: Ghostty sends it to the configured command only.
        let input = StartupInput.take(from: &request.env, terminal: request.terminalID)
        return (request, argv == nil && command == nil ? input : nil)
    }
}

extension CreateDetachedTerminalRequest: StartupInputCarrying {
    func takingStartupInput() -> (request: Self, input: StartupInput?) {
        var request = self
        let input = StartupInput.take(from: &request.env, terminal: request.terminalID)
        return (request, input)
    }
}

extension DaemonConnection {
    /// `request` without its startup input, and that input (``StartupInput``).
    func withoutStartupInput<R: DaemonRequest>(_ request: R) -> (request: R, input: StartupInput?) {
        guard let carrier = request as? any StartupInputCarrying else { return (request, nil) }
        let taken = carrier.takingStartupInput()
        guard let stripped = taken.request as? R else { return (request, nil) }
        return (stripped, taken.input)
    }

    /// Sends a terminal-creating request without its startup input (``StartupInput``), then writes that input
    /// once by the new terminal's id. A failure is not retried: Ghostty sends no input to a terminal that did not start.
    func spawning<R: DaemonRequest>(_ request: R, timeout: Duration?) async throws -> R.Response {
        let (request, input) = withoutStartupInput(request)
        let response = try await self.request(request, timeout: timeout)
        if let input { _ = try? await sendTerminalInput(input.terminalID, bytes: input.bytes) }
        return response
    }
}

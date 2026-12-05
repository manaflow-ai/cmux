public import Foundation

/// The app's diagnostic launch knobs that the daemon reads under its own names.
///
/// The app unsets every inherited `CMUX*` variable that is not a `CMUX_NEXT_*` launch knob
/// (`LaunchIdentity.stripInheritedEnvironment`), so a daemon variable set on the app's launch
/// never reached the daemon: `CMUX_TRACE_FLOWS` and `CMUX_TUI_DEBUG_SPANS` were stripped and the
/// daemon recorded nothing. A harness sets the `CMUX_NEXT_` name on the app; the daemon launch
/// passes the value on under the daemon's name, and the daemon's terminal hosts and holder inherit it.
///
/// ```swift
/// let knobs = DaemonDiagnosticKnobs(processEnvironment: ProcessInfo.processInfo.environment)
/// knobs.daemonEnvironment // ["CMUX_TRACE_FLOWS": "/tmp/flows"] for CMUX_NEXT_TRACE_FLOWS=/tmp/flows
/// ```
public nonisolated struct DaemonDiagnosticKnobs: Sendable, Equatable {
    /// App launch knob to daemon variable: key-press flow marks (scripts/cmux-next/trace.py), the
    /// create-path debug timing marks, the terminal host model (`holder`: the install's one holder
    /// instead of a host process per terminal; scripts/cmux-next/holder-dogfood.py, default off),
    /// the R-DAEMON-STATE stage switches (stage S1's input lane is on by default and `0` keeps its old
    /// path for one nightly; a switch is deleted with its old path when the stage passes;
    /// handoff/rewrites/R-DAEMON-STATE/DESIGN.md section 3). The R-LIFECYCLE keepers switch is deleted
    /// (PERF FLAGS): the keepers rule always runs, so `CMUX_NEXT_TUI_OWNER_KEEPERS` passes nothing. The client send
    /// buffer (CMUX-571, cmux-tui-platform transport.rs `CLIENT_SEND_BUFFER_BYTES`): `0` keeps the OS default on the
    /// daemon's client sockets, the base arm of terminal-throughput-bench.py --next-arm.
    public static let names: [(app: String, daemon: String)] = [
        ("CMUX_NEXT_TRACE_FLOWS", "CMUX_TRACE_FLOWS"),
        ("CMUX_NEXT_TUI_DEBUG_SPANS", "CMUX_TUI_DEBUG_SPANS"),
        ("CMUX_NEXT_TUI_TERMINAL_HOST_MODEL", "CMUX_TUI_TERMINAL_HOST_MODEL"),
        ("CMUX_NEXT_TUI_RDS_INPUT", inputLaneDaemonName),
        ("CMUX_NEXT_TUI_CLIENT_SEND_BUFFER", "CMUX_TUI_CLIENT_SEND_BUFFER"),
        // A full PTY table for a GUI proof: the holder refuses its first N PTY opens (cmux-holder
        // `TEST_OPENPTY_FAILURES_ENV`), so a tagged app shows the no-free-PTY state without taking the Mac's PTYs.
        ("CMUX_NEXT_HOLDER_TEST_OPENPTY_FAILURES", "CMUX_HOLDER_TEST_OPENPTY_FAILURES"),
    ]

    /// The R-DAEMON-STATE stage S1 input lane switch under the daemon's name.
    static let inputLaneDaemonName = "CMUX_TUI_RDS_INPUT"

    /// The switches the Chief owner's launch passes on too (`DaemonLauncher.chiefEnvironment`): the Chief owner is
    /// a cmux-tui daemon that follows the same rules as the app's own, so each switch's off value must reach it.
    static let chiefOwnerDaemonNames = [inputLaneDaemonName]

    /// The daemon variables to set, from the knobs present and non-empty in the app's environment.
    public let daemonEnvironment: [String: String]

    /// Reads the knobs from `processEnvironment` (the app's environment after its launch strip).
    public init(processEnvironment: [String: String]) {
        var environment: [String: String] = [:]
        for (app, daemon) in Self.names {
            if let value = processEnvironment[app], !value.isEmpty { environment[daemon] = value }
        }
        daemonEnvironment = environment
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.daemonEnvironment == rhs.daemonEnvironment }
}

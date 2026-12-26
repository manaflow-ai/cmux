import CmuxNextCompat
import Foundation

/// The environment a ``DaemonLauncher`` runs `server ensure` with, which the owner it starts inherits.
nonisolated enum DaemonOwnerEnvironment {
    /// `cmux_tui_core::test_owner`: the test process that a daemon and everything it starts end with.
    static let testOwnerKey = "CMUX_TUI_TEST_OWNER"

    /// The provider's environment, plus the state directory, config file, a fixed runtime base and, in a test process,
    /// the test owner.
    static func make(from provided: [String: String], configuration: DaemonLauncher.Configuration,
                     testOwner: String? = testOwner(of: ProcessInfo.processInfo.processName, pid: getpid())) -> [String: String] {
        var environment = provided
        // This authority is only for the app launcher's ensure call. The
        // daemon strips it before spawning the detached owner, so terminals
        // cannot later switch a shared owner back to their own backend.
        if environment["CMUX_NEXT_CLOUD_RUNTIME"] == "1" {
            environment["CMUX_NEXT_CLOUD_LAUNCHER"] = "1"
        }
        if let stateDirectory = configuration.stateDirectory { environment["CMUX_TUI_STATE_DIR"] = stateDirectory.path }
        if let configFile = configuration.configFile { environment["CMUX_TUI_CONFIG"] = configFile.path }
        // XDG_RUNTIME_DIR would win over TMPDIR in cmux-tui's socket lookup.
        environment["XDG_RUNTIME_DIR"] = nil
        environment["TMPDIR"] = configuration.runtimeBase.path
        applyRuntimeScope(to: &environment)
        // Set or cleared, never inherited: the app itself may have been started with one.
        environment[testOwnerKey] = configuration.outlivesTestProcess ? nil : testOwner
        return environment
    }

    /// `pid` when `process` is a test runner, nil in every other process. So no test has to ask for it: about 40 suites
    /// start owners, and one that was killed, crashed or cancelled before its last line left its owner and their
    /// terminals running for days. The app's owner outlives the app by design, so the app never gets one: the runners'
    /// names decide alone (``TestProcess`` without the environment, which a person or a UI test can set for an app).
    static func testOwner(of process: String, pid: pid_t) -> String? {
        TestProcess(processName: process, environment: [:]).matches ? String(pid) : nil
    }

    /// `CMUX_TUI_RUNTIME_SCOPE`: the owner's socket directory is scoped by this app's HOME when it is not the
    /// account's own, so an app on another HOME (a fresh-HOME launch check, an isolated profile) starts and
    /// reaches its own owner and never the one of another app of the same user. The usual single app has no
    /// scope, so its socket keeps the path it always had. Always set or cleared, never inherited.
    static func applyRuntimeScope(to environment: inout [String: String]) {
        environment["CMUX_TUI_RUNTIME_SCOPE"] = DaemonLaunchRules.runtimeScope(home: environment["HOME"])
    }
}

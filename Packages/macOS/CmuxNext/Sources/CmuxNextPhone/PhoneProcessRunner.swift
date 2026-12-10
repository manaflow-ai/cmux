public import Foundation

/// The real ``PhoneCommandRunning``: `/usr/bin/xcrun` children by default,
/// or, with no launcher, children whose first argument is the tool's path
/// (``AndroidPhoneBackend`` runs the SDK's `adb` and `emulator` that way).
public struct PhoneProcessRunner: PhoneCommandRunning {
    private let launcher: URL?
    /// The children's environment: this app's, with `DEVELOPER_DIR` set when an Xcode was given.
    private let environment: [String: String]?

    /// - Parameters:
    ///   - launcher: the program that runs every command; nil runs `arguments[0]`.
    ///   - developerDirectory: the Xcode `xcrun` uses (`DEVELOPER_DIR`); nil leaves `xcode-select`'s choice,
    ///     which on many Macs is the Command Line Tools, where `xcrun simctl` does not exist.
    public init(launcher: URL? = URL(fileURLWithPath: "/usr/bin/xcrun"), developerDirectory: String? = nil) {
        self.launcher = launcher
        environment = developerDirectory.map { directory in
            var environment = ProcessInfo.processInfo.environment
            environment["DEVELOPER_DIR"] = directory
            return environment
        }
    }

    public func run(_ arguments: [String], stdin: Data?, deadline: Duration) async throws -> PhoneCommandResult {
        let process = try PhoneProcess(launcher: launcher, arguments: arguments, environment: environment, stdin: stdin,
                                       stdoutFile: nil, captureStdout: true)
        let status = await process.waitForExit(deadline: deadline)
        return PhoneCommandResult(status: status, stdout: process.stdout, stderr: process.stderr)
    }

    public func start(_ arguments: [String], stdoutFile: URL?) async throws -> any PhoneRunningCommand {
        try PhoneProcess(launcher: launcher, arguments: arguments, environment: environment, stdin: nil,
                         stdoutFile: stdoutFile, captureStdout: false)
    }
}

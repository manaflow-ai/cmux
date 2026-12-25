public import AppKit
public import CmuxNextActions
public import Foundation
import os

/// Output of one bounded bundled-CLI invocation, decoupled from `CmuxNextDaemon`.
public nonisolated struct CLIRunOutput: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data

    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// One palette row's run of the bundled cmux CLI, told in one toast that its outcome replaces
/// (Run a PR as This App…, Edit cmux Live…): the command's error, or `done`, or the command's own
/// last line.
@MainActor
public struct CLIRowToast: Sendable {
    public typealias CLIRunner = @MainActor @Sendable (_ cli: URL, _ arguments: [String], _ timeout: Duration) async -> CLIRunOutput?

    private let id: String
    private let category: String
    private let didNotFinish: @MainActor @Sendable () -> String
    private let failed: @MainActor @Sendable (String) -> String
    private let runCLI: CLIRunner
    private let present: @MainActor @Sendable (_ id: String, _ message: String, _ duration: Duration, _ window: NSWindow) -> Void

    /// - Parameters:
    ///   - id: The toast's id, so each message replaces the last.
    ///   - category: The log category a message with no window goes to.
    ///   - didNotFinish: Why, when the command ran past its timeout.
    ///   - failed: The failure message around the command's reason.
    ///   - runCLI: Runs the bundled CLI with arguments and timeout.
    ///   - present: Shows the toast in a window.
    public init(id: String, category: String, didNotFinish: @escaping @MainActor @Sendable () -> String,
                failed: @escaping @MainActor @Sendable (String) -> String,
                runCLI: @escaping CLIRunner,
                present: @escaping @MainActor @Sendable (_ id: String, _ message: String, _ duration: Duration, _ window: NSWindow) -> Void) {
        self.id = id
        self.category = category
        self.didNotFinish = didNotFinish
        self.failed = failed
        self.runCLI = runCLI
        self.present = present
    }

    /// A toast for messages a caller words itself (``show(_:in:duration:)`` only).
    public init(id: String, category: String,
                present: @escaping @MainActor @Sendable (_ id: String, _ message: String, _ duration: Duration, _ window: NSWindow) -> Void) {
        self.init(id: id, category: category, didNotFinish: { "" }, failed: { $0 }, runCLI: { _, _, _ in nil }, present: present)
    }

    public nonisolated static func lastLine(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
    }

    /// Runs `cmux <arguments>` and shows how it went; `done` nil shows the command's last line.
    public func run(_ cli: URL, _ arguments: [String], timeout: Duration, done: String?,
                    in window: NSWindow?) async -> Result<[String: ActionResultValue], ActionWorkFailure> {
        let result = await runCLI(cli, arguments, timeout)
        guard let result, result.status == 0 else {
            let why = result.map { Self.lastLine($0.stderr) ?? Self.lastLine($0.stdout) ?? "exit \($0.status)" } ?? didNotFinish()
            let message = failed(why)
            show(message, in: window, duration: .seconds(12))
            var failure = ActionWorkFailure(message)
            failure.shown = true // the toast above already says it
            return .failure(failure)
        }
        if let line = done ?? Self.lastLine(result.stdout) { show(line, in: window, duration: .seconds(8)) }
        return .success(["output": .string(String(decoding: result.stdout, as: UTF8.self))])
    }

    public func show(_ message: String, in window: NSWindow?, duration: Duration) {
        guard let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            Logger(subsystem: "com.cmuxterm.app.next", category: category).info("\(category, privacy: .public): \(message, privacy: .public)")
            return
        }
        present(id, message, duration, window)
    }
}

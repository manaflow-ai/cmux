public import CmuxNextProcessEnvironment
public import Foundation

public typealias ProcessResult = CmuxNextProcessEnvironment.ProcessResult
public typealias PipeOutput = CmuxNextProcessEnvironment.PipeOutput
package typealias ProcessBox = CmuxNextProcessEnvironment.ProcessBox

/// Runs a child process off the main actor via ``ChildProcessRunner``, mapping ``ProcessRunnerError``
/// to ``DaemonError`` so daemon callers and tests keep exact error types.
public struct ProcessRunner {
    public init() {}

    @concurrent public static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]?,
        stdin: Data? = nil,
        timeout: Duration?,
        progressIdle: Duration? = nil,
        // Opt-in diagnostic/reply retention, independent of the child's upload/file size. Both
        // streams are bounded; nil preserves the complete-output contract for existing callers.
        outputTailBytes: Int? = nil,
        // Each stderr line as the child writes it (a CLI's progress lines), on a queue of its own;
        // the last one once the child exits. Nil reads stderr only after exit, as before.
        stderrLine: (@Sendable (String) -> Void)? = nil,
        // Each stdout write while `progressIdle` watches it (a restore progress event), on the watch's queue.
        // Stderr writes still hold the idle bound but are not reported here: a refused replace's JSON
        // error on stderr read as the new owner's restore (ReplaceHealthTests, after #55157).
        progressed: (@Sendable () -> Void)? = nil,
        // Each stdout line the same way (`server ensure --restore-progress`'s progress lines). The
        // reply is still in the result's `stdout`; the progress count above is unchanged.
        stdoutLine: (@Sendable (String) -> Void)? = nil,
        clock: any Clock<Duration>
    ) async throws -> ProcessResult {
        do {
            return try await ChildProcessRunner.run(
                executable: executable,
                arguments: arguments,
                environment: environment,
                stdin: stdin,
                timeout: timeout,
                progressIdle: progressIdle,
                outputTailBytes: outputTailBytes,
                stderrLine: stderrLine,
                progressed: progressed,
                stdoutLine: stdoutLine,
                clock: clock
            )
        } catch let error as ProcessRunnerError {
            throw Self.mapError(error)
        }
    }

    package static func waitForDeadline(
        timeout: Duration?,
        progressIdle: Duration?,
        clock: any Clock<Duration>,
        progress: (@Sendable () -> Int)?
    ) async throws {
        do {
            try await ChildProcessRunner.waitForDeadline(timeout: timeout, progressIdle: progressIdle, clock: clock, progress: progress)
        } catch let error as ProcessRunnerError {
            throw Self.mapError(error)
        }
    }

    private static func mapError(_ error: ProcessRunnerError) -> DaemonError {
        switch error {
        case .launchFailed(let detail): .launchFailed(detail)
        case .timedOut(let what): .timedOut(what)
        }
    }
}

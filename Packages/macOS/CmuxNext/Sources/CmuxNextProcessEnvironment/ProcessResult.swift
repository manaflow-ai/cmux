public import Foundation

public struct ProcessResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data

    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Errors thrown by ``ChildProcessRunner`` and ``PipeOutput``; mapped to `DaemonError` by `CmuxNextDaemon.ProcessRunner`.
public enum ProcessRunnerError: Error, Sendable, Equatable, CustomStringConvertible {
    case launchFailed(String)
    case timedOut(String)

    public var description: String {
        switch self {
        case .launchFailed(let detail): "process launch failed: \(detail)"
        case .timedOut(let what): "timed out: \(what)"
        }
    }
}

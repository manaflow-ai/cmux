public import CmuxNextProcessEnvironment

public typealias DeadlineExceeded = CmuxNextProcessEnvironment.DeadlineExceeded
public typealias ChildProcess = CmuxNextProcessEnvironment.ChildProcess
public typealias ChildProcessError = CmuxNextProcessEnvironment.ChildProcessError
package typealias LineSplitter = CmuxNextProcessEnvironment.LineSplitter
public typealias CloudLinkEvent = CmuxNextProcessEnvironment.CloudLinkEvent
public typealias CloudMachineSecrets = CmuxNextProcessEnvironment.CloudMachineSecrets

/// Forwards ``CmuxNextProcessEnvironment/withDeadline(_:operation:)`` for existing `CmuxNextCloud` callers.
public func withDeadline<T: Sendable>(
    _ timeout: Duration,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await CmuxNextProcessEnvironment.withDeadline(timeout, operation: operation)
}

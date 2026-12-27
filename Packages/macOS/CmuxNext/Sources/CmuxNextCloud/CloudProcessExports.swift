public import CmuxNextCompat
public import CmuxNextProcessEnvironment

public typealias DeadlineExceeded = CmuxNextProcessEnvironment.DeadlineExceeded
public typealias CloudMachineSecrets = CmuxNextProcessEnvironment.CloudMachineSecrets
package typealias ChildProcess = CmuxNextProcessEnvironment.ChildProcess
package typealias ChildProcessError = CmuxNextProcessEnvironment.ChildProcessError
package typealias LineSplitter = CmuxNextProcessEnvironment.LineSplitter
package typealias CloudLinkEvent = CmuxNextProcessEnvironment.CloudLinkEvent

package func withDeadline<T: Sendable>(
    _ duration: Duration,
    label: String,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await CmuxNextProcessEnvironment.withDeadline(duration, label: label, operation)
}

package func withDeadline<T: Sendable, C: Clock & Sendable>(
    _ duration: Duration,
    label: String,
    clock: C,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T where C.Duration == Duration {
    try await CmuxNextProcessEnvironment.withDeadline(duration, label: label, clock: clock, operation)
}

public typealias FeedServiceError = CmuxNextCompat.FeedServiceError

extension CloudAuth: CloudSignedInIdentityProviding {}

import Foundation
import os

private nonisolated let enrollLogger = Logger(subsystem: "com.cmuxterm.cmux-next", category: "agent-pane")

extension AcpmuxHost {
    /// One clear, non-transient error surfaced when `person.enroll_unavailable` cannot be resolved
    /// by a handoff (backoff active, freshly-launched daemon, or untrusted daemon binary).
    static let enrollUnavailableReason =
        "the agent service cannot verify this app (person.enroll_unavailable); reinstall cmux or undo any live daemon swap"

    static func enrollUnavailableFailure(_ status: AcpmuxStatus, environment: AcpmuxEnvironment) -> AgentPaneHostError {
        failure(environment, .refused(Self.enrollUnavailableReason),
                detail: "pid \(status.pid ?? -1): \(AcpmuxPersonKey.enrollUnavailable)")
    }

    static func untrustedExecutableFailure(_ path: String, environment: AcpmuxEnvironment) -> AgentPaneHostError {
        let why = "the agent service binary is not signed by cmux's team (\(path)); reinstall cmux or undo any live daemon swap"
        enrollLogger.error("acpmux daemon executable untrusted: \(path, privacy: .public)")
        return failure(environment, .refused(why), detail: path)
    }

    /// Reconnect enroll: never stops the daemon; surfaces `enrollUnavailableFailure` for signed apps.
    static func enrollForReconnect(_ status: AcpmuxStatus, environment: AcpmuxEnvironment) async throws {
        let outcome = await AcpmuxPersonKey.enrollOutcome(status, environment: environment, mayHandOff: false)
        if outcome == .enrollUnavailable, !environment.passesPersonKeyAtSpawn {
            throw enrollUnavailableFailure(status, environment: environment)
        }
    }

    /// Existing-daemon enroll when `startsDaemon` is true: returns `true` if a handoff stopped the daemon,
    /// or throws a non-transient refusal when `person.enroll_unavailable` is backing off / untrusted.
    static func enrollForExisting(_ status: AcpmuxStatus, stale: Bool, environment: AcpmuxEnvironment) async throws -> Bool {
        if stale { return true }
        let outcome = await AcpmuxPersonKey.enrollOutcome(status, environment: environment)
        if outcome == .enrollUnavailable {
            throw enrollUnavailableFailure(status, environment: environment)
        }
        return outcome == .handedOff
    }

    /// Post-launch enroll: never hands off a freshly-launched daemon on `person.enroll_unavailable`,
    /// since restarting it again cannot fix a signature/key mismatch and would return a dead endpoint and loop.
    static func enrollAfterLaunch(_ status: AcpmuxStatus, launched: AcpmuxDaemonLauncher.Launched,
                                  environment: AcpmuxEnvironment) async throws {
        let outcome = await AcpmuxPersonKey.enrollOutcome(status, environment: environment,
                                                          mayHandOff: Self.mayHandOff(after: launched),
                                                          allowEnrollUnavailableHandoff: false)
        if outcome == .enrollUnavailable {
            throw enrollUnavailableFailure(status, environment: environment)
        }
    }
}

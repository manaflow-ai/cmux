import Foundation

/// Daemon-backed chat triage RPCs (`_acpmux/snooze`, `_acpmux/settle`, `_acpmux/auto_settle`)
/// on the acpmux socket, mirroring ``AcpmuxChatArchive``.
public nonisolated struct AcpmuxChatTriage: Sendable {
    let socketPath: String

    public init(socketPath: String) { self.socketPath = socketPath }

    /// Snooze until a Unix-ms deadline.
    @concurrent public func snooze(sessionId: String, untilMs: UInt64) async throws {
        _ = try await AcpmuxStatusClient.call(
            socketPath: socketPath,
            method: "_acpmux/snooze",
            params: ["sessionId": sessionId, "until": NSNumber(value: untilMs)],
            deadline: AcpmuxEnvironment.answerDeadline
        )
    }

    /// Snooze until the agent needs the user (`"needed"`).
    @concurrent public func snoozeUntilNeeded(sessionId: String) async throws {
        _ = try await AcpmuxStatusClient.call(
            socketPath: socketPath,
            method: "_acpmux/snooze",
            params: ["sessionId": sessionId, "until": "needed"],
            deadline: AcpmuxEnvironment.answerDeadline
        )
    }

    /// Wake a snoozed chat immediately (`until: null`).
    @concurrent public func wake(sessionId: String) async throws {
        _ = try await AcpmuxStatusClient.call(
            socketPath: socketPath,
            method: "_acpmux/snooze",
            params: ["sessionId": sessionId, "until": NSNull()],
            deadline: AcpmuxEnvironment.answerDeadline
        )
    }

    /// Mark a chat done/settled (`settled: true`) or reopen it (`settled: false`).
    @concurrent public func setSettled(sessionId: String, settled: Bool) async throws {
        _ = try await AcpmuxStatusClient.call(
            socketPath: socketPath,
            method: "_acpmux/settle",
            params: ["sessionId": sessionId, "settled": settled],
            deadline: AcpmuxEnvironment.answerDeadline
        )
    }

    /// Toggle per-chat auto-settle opt-out (`never: true` sets `autoSettle=never`).
    @concurrent public func setNeverSettle(sessionId: String, never: Bool) async throws {
        _ = try await AcpmuxStatusClient.call(
            socketPath: socketPath,
            method: "_acpmux/auto_settle",
            params: ["sessionId": sessionId, "never": never],
            deadline: AcpmuxEnvironment.answerDeadline
        )
    }
}

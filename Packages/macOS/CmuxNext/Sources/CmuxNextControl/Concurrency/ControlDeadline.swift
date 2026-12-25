public import CmuxNextCompat

/// Races async work against a deadline without waiting for the loser. Time
/// the main thread spends in Chromium's start moves the deadline out
/// (`MainThreadEngineStart`).
///
/// A task group would wait for a child that ignores cancellation (a
/// continuation parked on another process's reply), turning a deadline into
/// a hang. Here the first of {result, deadline} resumes the caller; the
/// other side is cancelled and its eventual result dropped.
public struct ControlDeadline: Sendable {
    public static let shared = Self()
    public func run<T: Sendable>(
        method: String,
        deadline: ContinuousClock.Instant,
        startsTerminal: Bool = false,
        countingFrom mark: MainThreadEngineStart.Mark? = nil,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let limit = max(deadline - .now, .zero)
        let timeout = startsTerminal ? ControlError.terminalStartTimeout(method, after: limit) : ControlError.timeout(method, after: limit)
        return try await MainThreadEngineStart.shared.race(deadline: deadline, countingFrom: mark, timeout: timeout, operation)
    }
}

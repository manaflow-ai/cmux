import Foundation
import Observation

// Portable (Observation and a Clock only): LiveKeyedCreation.swift, which every platform compiles, waits on it
// (#74975), so it no longer sits in LiveCoordinator+PushReply.swift's `#if os(iOS)`, where the kit's macOS build
// could not see it.

/// Resolves true once `condition` reads true (Observation re-arms after each
/// change), or false when `budget` ends or the task is cancelled.
@MainActor
public final class ObservationWait {
    private let condition: @MainActor () -> Bool
    private let clock: any Clock<Duration>
    private let budget: Duration
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timer: Task<Void, Never>?

    public init(_ condition: @escaping @MainActor () -> Bool, clock: any Clock<Duration> = ContinuousClock(), budget: Duration) {
        self.condition = condition
        self.clock = clock
        self.budget = budget
    }

    public var value: Bool {
        get async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    let clock = self.clock, budget = self.budget
                    self.timer = Task { [weak self] in
                        do { try await clock.sleep(for: budget) } catch { return }
                        self?.finish(false)
                    }
                    self.arm()
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.finish(false) }
            }
        }
    }

    private func arm() {
        guard continuation != nil else { return }
        let ready = withObservationTracking { condition() } onChange: { [weak self] in
            Task { @MainActor in self?.arm() }
        }
        if ready { finish(true) }
    }

    private func finish(_ result: Bool) {
        timer?.cancel()
        timer = nil
        continuation?.resume(returning: result)
        continuation = nil
    }
}

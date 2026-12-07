public import Foundation

/// Work a Cloud start needs done before one later step, not before every step: it starts at once and runs beside
/// the steps in between, so it costs the start only the time it outlasts them.
@MainActor public final class CloudStartBeside<Value: Sendable> {
    private let task: Task<Value, Never>

    public init(_ work: @escaping @MainActor @Sendable () async -> Value) {
        task = Task { await work() } // task-owner: CloudStartBeside: awaited before the step that needs it, cancelled when the start lets go of it
    }

    /// A start that ends before the step that needs the work (a failure, a cancellation) ends the work with it.
    nonisolated deinit { task.cancel() }

    /// What the work answered, once it has.
    public var value: Value { get async { await task.value } }

    /// What the work answered, and the time it ran past the steps beside it marked as the step `name` on `steps`
    /// (0 ms when it had finished first), so a start's `stages_ms` still shows a wait on it.
    public func awaited(marking name: String, on steps: CloudStartSteps) async -> Value {
        let value = await task.value
        steps.done(name)
        return value
    }

    /// ``awaited(marking:on:)`` when the step after it needs the work; when it does not, `name` is marked at once
    /// (0 ms) and the work goes on beside, unawaited (nil).
    public func awaited(marking name: String, on steps: CloudStartSteps, if needed: Bool) async -> Value? {
        guard needed else { steps.done(name); return nil }
        return await awaited(marking: name, on: steps)
    }
}

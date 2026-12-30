import os

/// The launch marks a launch read records, in order, from any thread (its `mark` runs on the read's lane).
public nonisolated final class LaunchMarks: Sendable {
    public init() {}
    private let recorded = OSAllocatedUnfairLock<[String]>(initialState: [])

    /// The marks so far.
    public var names: [String] { recorded.withLock { $0 } }

    /// Records `name` (pass as a launch read's `mark`).
    public func record(_ name: String) {
        recorded.withLock { $0.append(name) }
    }
}

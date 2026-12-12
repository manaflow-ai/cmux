#if DEBUG
import Foundation

/// Where the conversation's main-thread time goes, for the conversation bench
/// (`cmux-next-ios/verify/chief-bench.md`). Nothing is timed until a recorder sets ``record``.
@MainActor
public struct ConversationBenchSections {
    public init() {}
    /// Told each timed section's name and how long it took (seconds). Nil: nothing is timed.
    public static var record: ((_ name: String, _ seconds: Double) -> Void)?

    /// Runs `body`, timing it under `name` when a recorder listens.
    @inline(__always)
    public static func measure<T>(_ name: @autoclosure () -> String, _ body: () throws -> T) rethrows -> T {
        guard let record else { return try body() }
        let start = ProcessInfo.processInfo.systemUptime
        defer { record(name(), ProcessInfo.processInfo.systemUptime - start) }
        return try body()
    }

    /// The start of a section a caller ends with ``end(_:since:)``; 0 when nothing listens.
    @inline(__always)
    public static func begin() -> Double { record == nil ? 0 : ProcessInfo.processInfo.systemUptime }

    @inline(__always)
    public static func end(_ name: @autoclosure () -> String, since start: Double) {
        guard let record, start > 0 else { return }
        record(name(), ProcessInfo.processInfo.systemUptime - start)
    }
}
#endif

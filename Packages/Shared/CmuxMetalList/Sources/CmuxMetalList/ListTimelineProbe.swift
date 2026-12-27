// PROBE (scratch, not for merge): a timeline of the list's frames, GPU ends and drop events.
import Foundation
import QuartzCore

public enum ListTimelineProbe {
    nonisolated(unsafe) public static var log: (@Sendable (String) -> Void)?
    nonisolated(unsafe) static var autoscrolling = false
    /// Work inside a frame's build by kind: count and ms (PROBE).
    nonisolated(unsafe) static var spent: [String: (n: Int, ms: Double)] = [:]
    @inline(__always) static func measure<T>(_ name: String, _ body: () -> T) -> T {
        guard log != nil else { return body() }
        let start = CACurrentMediaTime()
        let value = body()
        let ms = (CACurrentMediaTime() - start) * 1000
        let old = spent[name] ?? (0, 0)
        spent[name] = (old.n + 1, old.ms + ms)
        return value
    }
}

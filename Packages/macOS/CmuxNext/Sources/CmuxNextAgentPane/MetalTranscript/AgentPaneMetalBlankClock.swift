import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// How long the Metal half showed nothing a reader could see (`debug.metal_transcript` `blank_frame_ms`): its cover,
/// or a frame that drew no row, while the half was on screen in a visible window and its page had drawn. Time the
/// pane spent hidden, in another workspace or before the page drew is not counted (verify on ea00197: 285988 ms for
/// a hidden pane's inject, nothing for a cold launch whose half stayed covered 1.07 to 1.57 s after React drew).
struct AgentPaneMetalBlankClock {
    /// The longest blank stretch, in ms, and what the half was then (nil: none).
    private(set) var longest: Int?
    private(set) var why: String?
    /// The stretch under way: when it began, what it is, and when the half was last seen blank on screen.
    private var since: Date?
    private var sinceWhy = ""
    private var lastSeen: Date?

    /// The half's state at `now`: whether it shows nothing (`blank`), whether a reader could see it (`seen`: on screen,
    /// window visible, page drawn). A stretch ends when the half draws a row or stops being seen; one that ends unseen
    /// counts to the last moment it was seen.
    mutating func note(blank: Bool, seen: Bool, why: @autoclosure () -> String, now: Date = Date()) {
        if blank, seen {
            if since == nil { since = now; sinceWhy = why() }
            lastSeen = now
            return
        }
        guard let start = since else { return }
        end(start, at: seen ? now : lastSeen ?? start)
    }

    /// The longest stretch, counting the one under way to the last time it was noted.
    var value: (ms: Int, why: String)? {
        var best = longest.map { ($0, why ?? "") }
        if let since, let lastSeen {
            let ms = Self.ms(since, lastSeen)
            if ms > (best?.0 ?? -1) { best = (ms, sinceWhy) }
        }
        return best
    }

    private mutating func end(_ start: Date, at stop: Date) {
        let ms = Self.ms(start, stop)
        if ms > (longest ?? -1) { longest = ms; why = sinceWhy }
        since = nil
        lastSeen = nil
    }

    /// Whole ms from `start` to `stop`, rounded: a `Date` carries seconds as a Double, so 0.3 s reads 299.99 ms.
    private static func ms(_ start: Date, _ stop: Date) -> Int { Int((stop.timeIntervalSince(start) * 1000).rounded()) }
}
#endif

import Foundation
import os

/// Step timestamps of one Chief connection to a Mac, for measuring what opening Chief and sending
/// wait for: one log line per step with the milliseconds since the connection began and, for a
/// request, how long it took. Counts and sizes only, never message text.
///
/// Read them with `log stream --predicate 'subsystem == "dev.cmux.mobile.chief"'`.
struct ChiefTimeline: Sendable {
    private static let log = Logger(subsystem: "dev.cmux.mobile.chief", category: "timeline")
    private static let clock = ContinuousClock()
    private let id = String(UUID().uuidString.prefix(4))
    private let began = ChiefTimeline.clock.now

    /// Now, to hand back to ``mark(_:since:)``.
    func now() -> ContinuousClock.Instant { Self.clock.now }

    /// Logs `step` at its time since the connection began; with `since`, how long the step took.
    func mark(_ step: String, since: ContinuousClock.Instant? = nil) {
        let at = Self.ms(Self.clock.now - began)
        if let since {
            let took = Self.ms(Self.clock.now - since)
            Self.log.notice("chief \(id, privacy: .public) +\(at, privacy: .public)ms \(step, privacy: .public) took=\(took, privacy: .public)ms")
        } else {
            Self.log.notice("chief \(id, privacy: .public) +\(at, privacy: .public)ms \(step, privacy: .public)")
        }
    }

    private static func ms(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}

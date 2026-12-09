import Foundation

/// Turns what the service says about a Mac's liveness (`awake` in `hello`, `presence` and the Mac lists, API 0.21.0,
/// PROTOCOL.md "Mac liveness") into the verdicts the connection ledger judges stretches by
/// (``ConnectionLedger/macLiveness(macID:verdict:at:)``).
///
/// Pure and timer-free: events and the ledger's own foreground tick drive it.
///
/// A ledger verdict covers a stretch back to the previous one and holds forward only until the next
/// (docs/OBSERVABILITY.md "Re-judged, not final"), so a Mac that sleeps for ten minutes needs the verdict said again
/// all along, not once. While a Mac is held asleep, ``tick(at:)`` says it again at every tick, up to
/// ``Rules/staleAfter`` after the service last said so. After that the verdict is stale: the tracker says
/// `unknown` once and stops, so a service the phone no longer hears from never excuses time on its own word.
///
/// Only `asleep` is held. An `awake` or missing verdict excuses nothing, so it is only passed on to end a hold (the
/// Mac woke, or reconnected and has not pinged yet): every other time the ledger already counts the time as it would
/// without a verdict, and saying so would only grow its evidence.
public struct MacLivenessTracker: Sendable {
    public typealias Instant = ContinuousClock.Instant
    public typealias Verdict = ConnectionLedger.Verdict

    public struct Rules: Sendable, Equatable {
        /// How long an `asleep` verdict stands after the service last said it. The service closes a pinging Mac's socket
        /// that went quiet at 90 s (`GONE_MS`) and phones then hear it offline, and the phone's Mac list refreshes at least
        /// every 30 s while a Mac is online, so a live service renews it well inside this.
        public var staleAfter: Duration = .seconds(120)

        public init(staleAfter: Duration = .seconds(120)) {
            self.staleAfter = staleAfter
        }
    }

    public let rules: Rules
    /// The Macs held asleep, with when the service last said so.
    private var asleep: [String: Instant] = [:]

    public init(rules: Rules = .init()) {
        self.rules = rules
    }

    /// The Macs held asleep now (tests, diagnostics).
    public var heldAsleep: [String] { asleep.keys.sorted() }

    /// What a listing or a `presence` frame says about a Mac. Returns the verdict to give the ledger now, nil when there
    /// is nothing to say. An offline Mac is the link's own state (presence), not a verdict: it ends any hold.
    public mutating func observe(macID: String, online: Bool, awake: Bool?, at instant: Instant) -> Verdict? {
        guard online else {
            asleep[macID] = nil
            return nil
        }
        switch awake {
        case false?:
            asleep[macID] = instant
            return .asleep
        case true?:
            return asleep.removeValue(forKey: macID) == nil ? nil : .awake
        case nil:
            return asleep.removeValue(forKey: macID) == nil ? nil : .unknown
        }
    }

    /// The foreground tick: says again what is still held, and ends what went stale with one `unknown`.
    public mutating func tick(at instant: Instant) -> [(macID: String, verdict: Verdict)] {
        var said: [(macID: String, verdict: Verdict)] = []
        for macID in asleep.keys.sorted() {
            guard let last = asleep[macID] else { continue }
            if instant - last <= rules.staleAfter {
                said.append((macID, .asleep))
            } else {
                asleep[macID] = nil
                said.append((macID, .unknown))
            }
        }
        return said
    }

    /// The Mac was removed or its link session ended.
    public mutating func forget(macID: String) {
        asleep[macID] = nil
    }

    /// Everything ends (sign-out).
    public mutating func reset() {
        asleep = [:]
    }
}

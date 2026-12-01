internal import CmuxNextHomeModel

/// Runs the Rust Home source op `op` (`home_source.*`, cmux-home-rules) on `input`; a failed call
/// is a bug (asserted in debug) and answers `fallback`, the most conservative reply.
nonisolated func homeSourceRule<In: Encodable, Out: Decodable>(_ op: String, _ input: In, fallback: @autoclosure () -> Out) -> Out {
    do { return try HomeRules.call("home_source.\(op)", input) } catch { assertionFailure("\(error)"); return fallback() }
}

/// One read at a time; a request during a read runs one more read after it
/// (`home_source.readQueue`): `DaemonHomeSource`'s inbox reread, `HomeInboxSource.refresh`,
/// `HomeSidebarLaunchCache.save`.
nonisolated struct HomeReadQueue: Codable, Equatable, Sendable {
    var running = false
    var again = false

    /// An input to the queue.
    enum Event: Encodable, Sendable {
        case request
        case finished(stale: Bool)
        case stopped

        func encode(to encoder: any Encoder) throws {
            switch self {
            case .request:
                var single = encoder.singleValueContainer()
                try single.encode("request")
            case .stopped:
                var single = encoder.singleValueContainer()
                try single.encode("stopped")
            case let .finished(stale):
                var single = encoder.singleValueContainer()
                try single.encode(["finished": ["stale": stale]])
            }
        }
    }

    private struct Request: Encodable { var state: HomeReadQueue; var event: Event }
    private struct Step: Decodable { var state: HomeReadQueue; var start: Bool; var again: Bool }

    /// Steps the queue on `event`; true when Swift starts a read now (`request`) or runs one more
    /// (`finished`).
    mutating func step(_ event: Event) -> Bool {
        let fallback = Self.fallback(self, event)
        let step: Step = homeSourceRule("readQueue", Request(state: self, event: event), fallback: fallback)
        self = step.state
        return step.start || step.again
    }

    /// A failed call: a request reads now, anything else ends the reads (never a stuck queue).
    private static func fallback(_ state: HomeReadQueue, _ event: Event) -> Step {
        guard case .request = event else { return Step(state: HomeReadQueue(), start: false, again: false) }
        return Step(state: HomeReadQueue(running: true, again: false), start: !state.running, again: false)
    }
}

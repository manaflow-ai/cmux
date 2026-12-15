import Testing
@testable import CmuxMobileLive

/// Moves a ``DaemonTerminalSession``'s clock (a ``LinkTestClock``) for a test of its self-recovery:
/// the liveness check's looks at the channel and its ping.
///
/// Time moves only while the check waits on the clock and on nothing else: by one
/// ``DaemonTerminalSession/livenessTick`` when it waits for its next look, by the ping's timeout
/// when it pings a channel that does not answer. A ping on a channel that answers is never cut
/// short: the driver waits for its answer. So the check looks at the channel at the same instants
/// of the session's clock whatever else the Mac running the test does; a loaded runner only makes
/// the waits between moves longer. The waits have a watchdog (``waitUntil(_:within:sourceLocation:_:)``)
/// that ends a test that would hang; it never decides an outcome.
@MainActor
struct SessionClockDriver {
    let clock: LinkTestClock
    let session: DaemonTerminalSession
    /// Whether the channel the session is on answers a ping now.
    var pingsAnswer: @MainActor () -> Bool = { true }
    /// Whether the link's own ping, or the channel's second ping, is answered now (a session with
    /// a ``TerminalLinkCheck``).
    var linkAnswers: @MainActor () -> Bool = { true }
    /// Runs before each move, while the check waits on the clock (a test that feeds the channel
    /// between the check's looks).
    var beforeEachMove: @MainActor () async throws -> Void = {}

    /// How far the clock moves next, once the check waits on it: its next look (its sleep is on
    /// the clock, due a tick from now), or the timeout of a ping the channel will not answer (the
    /// timeout and the request's own deadline are both on the clock). Nil while the check runs,
    /// waits for an answer, or is not armed.
    private func step() -> Duration? {
        let now = clock.now
        switch session.livenessWait {
        case .tick:
            let tick = DaemonTerminalSession.livenessTick
            return clock.isSleeping(until: now.advanced(by: tick)) ? tick : nil
        case .ping where !pingsAnswer():
            let timeout = session.livenessPingTimeout
            let due = now.advanced(by: timeout)
            return clock.isSleeping(untilAll: [due, due]) ? timeout : nil
        case .link where !linkAnswers():
            let wait = session.livenessLinkWait
            let due = now.advanced(by: wait)
            return clock.isSleeping(untilAll: [due, due]) ? wait : nil
        case .grace:
            let grace = session.livenessLinkGrace
            return clock.isSleeping(until: now.advanced(by: grace)) ? grace : nil
        case .ping, .link, nil:
            return nil
        }
    }

    /// Moves the clock, a step each time the check waits on it, until `condition` holds. Returns
    /// how much the clock moved.
    @discardableResult
    func run(_ what: String, until condition: @MainActor () -> Bool,
             sourceLocation: SourceLocation = #_sourceLocation) async throws -> Duration {
        let start = clock.now
        while !condition() {
            var next: Duration?
            try await waitUntil("\(what), or the liveness check to wait on the session's clock",
                                sourceLocation: sourceLocation) {
                next = step()
                return condition() || next != nil
            }
            guard !condition(), let next else { break }
            try await beforeEachMove()
            clock.advance(by: next)
        }
        return start.duration(to: clock.now)
    }

    /// Moves the clock by `duration`, a step each time the check waits on it.
    func run(for duration: Duration, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let end = clock.now.advanced(by: duration)
        try await run("\(duration) on the session's clock", until: { clock.now >= end }, sourceLocation: sourceLocation)
    }
}

/// A deadline clock whose sleeps end only when the sleeping task is cancelled.
///
/// Inject it wherever production code races real work against a wall-clock
/// timeout, so a loaded simulator cannot let the timeout win and the test
/// checks the behavior instead of the machine's speed.
struct NeverFiringClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    var now: Instant { Instant(offset: .zero) }

    var minimumResolution: Duration { .zero }

    func sleep(until _: Instant, tolerance _: Duration?) async throws {
        let (pending, continuation) = AsyncStream<Never>.makeStream()
        defer { continuation.finish() }
        // AsyncStream iteration returns when the sleeping task is cancelled.
        for await _ in pending {}
        throw CancellationError()
    }
}

import Testing

/// Waits until `condition` holds: the wait of a test that waits on an event (an attach, a
/// write the fake daemon recorded, a published state). The watchdog counts only time the test
/// process was awake (``AwakeDeadline``) and only ends a test that would otherwise hang; it never
/// decides an outcome, so a loaded runner makes the wait longer, never red.
///
/// It replaced a private copy in each terminal suite that polled a fixed number of times (200 to
/// 500 polls of 10 ms, 2 to 5 s) and failed at the end: under load those polls ran out while the
/// session was still working, and each suite failed a different test (T38: 0, 8 and 57 issues at
/// three commits with the same tests).
@MainActor
func waitUntil(_ what: String = "the condition", within watchdog: Duration = .seconds(60),
               sourceLocation: SourceLocation = #_sourceLocation,
               _ condition: @MainActor () -> Bool) async throws {
    var deadline = AwakeDeadline(watchdog)
    while !condition(), deadline.hasTimeLeft() {
        try await Task.sleep(for: .milliseconds(5)) // test: the poll interval of a watchdog wait, not a timing
    }
    try #require(condition(), "timed out waiting for \(what)", sourceLocation: sourceLocation)
}

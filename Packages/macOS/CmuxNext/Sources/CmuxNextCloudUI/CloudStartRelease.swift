import CmuxNextWakeups

/// How a Cloud chat start lets go of a machine it made for itself and then gave up on: the delete is tried again,
/// never once. Production 2026-12-01 (NIGHTLY, 10 new chats): every machine the start gave up on answered its one
/// delete with "still runs", because the delete came while the machine's create was still finishing, and was left
/// for the person to delete by hand. 4 more tries over about 40 s cover a create that lands late; a machine that
/// still refuses is named in the failure, as before.
package struct CloudStartRelease {
    package let tries: Int
    package let pause: @MainActor (Int) async -> Void

    package init(tries: Int, pause: @escaping @MainActor (Int) async -> Void) {
        self.tries = tries
        self.pause = pause
    }

    package static let standard = CloudStartRelease(tries: 4) { attempt in
        var backoff = Backoff(initial: .seconds(3), maximum: .seconds(20), multiplier: 2)
        for _ in 0..<attempt { _ = backoff.next() }
        try? await backoff.wait(owner: "cloud.start.release")
    }

    /// Runs `delete` until it succeeds, or throws its last error after `tries` more tries (or on cancellation).
    @MainActor package func run(_ delete: () async throws -> Void) async throws {
        var attempt = 0
        while true {
            do { return try await delete() } catch {
                guard attempt < tries, !Task.isCancelled else { throw error }
                await pause(attempt)
                attempt += 1
            }
        }
    }
}

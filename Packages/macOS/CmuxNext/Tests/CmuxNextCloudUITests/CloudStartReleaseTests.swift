import CmuxNextCloudUI
import Testing

/// Production 2026-12-01: a start that gave up on its new machine tried one delete, which the machine refused while its
/// create was still finishing, and left the machine running ("still runs"). Leo, 2026-12-01: "normal cloud working is
/// the gate to launch". The release now tries again, so a create that lands late is deleted, not orphaned.
@MainActor
struct CloudStartReleaseTests {
    struct Refused: Error {}

    @Test func aDeleteRefusedWhileTheCreateFinishesIsTriedAgainAndLands() async throws {
        var calls = 0
        var paused: [Int] = []
        try await CloudStartRelease(tries: 4) { paused.append($0) }.run {
            calls += 1
            if calls < 3 { throw Refused() }
        }
        #expect(calls == 3)
        #expect(paused == [0, 1])
    }

    @Test func aDeleteThatNeverLandsThrowsAfterItsTries() async {
        var calls = 0
        await #expect(throws: Refused.self) {
            try await CloudStartRelease(tries: 4) { _ in }.run { calls += 1; throw Refused() }
        }
        #expect(calls == 5)
    }

    @Test func theStandardReleaseTriesFourMoreTimes() {
        #expect(CloudStartRelease.standard.tries == 4)
    }
}

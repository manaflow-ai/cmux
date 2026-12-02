import CmuxNextCloudUI
import Testing

/// A named Cloud start reads the machine list again before it refuses (production 2026-12-01: 4 of 11 new Cloud
/// chats stopped in 6 to 46 s on a busy team's list read while the next read answered), and a refusal names what
/// failed instead of guessing that a machine by the name exists.
@MainActor @Suite
struct CloudStartListRereadTests {
    @Test func aListThatLandsOnASecondReadStartsInsteadOfRefusing() async throws {
        let request = CloudStartSessionRequest(name: "zoe-core-08", agent: "claude")
        var reads = 0, paused: [Int] = []
        try await request.requireFreshNamedList(isFresh: { reads >= 2 }, refresh: { reads += 1 }, check: {},
                                                failure: { "the server is overloaded" }, reread: .init(tries: 2) { paused.append($0) })
        #expect(reads == 2)
        #expect(paused == [0])
    }

    @Test func theAppsStartReadsTwiceMore() { #expect(CloudStartSessionRequest.ListReread.standard.tries == 2) }

    @Test func aListThatNeverLandsIsReadAtMostThreeTimesThenNamesTheFailure() async throws {
        let request = CloudStartSessionRequest(name: "zoe-core-08", agent: "claude")
        var reads = 0
        do {
            try await request.requireFreshNamedList(isFresh: { false }, refresh: { reads += 1 }, check: {},
                                                    failure: { "cmux Cloud didn't answer in time. Try again." }, reread: .init(tries: 2) { _ in })
            Issue.record("a list that never read must refuse")
        } catch let refusal as CloudStartSessionRequest.Refusal {
            #expect(reads == 3)
            #expect(!refusal.message.contains("may already exist"), "\(refusal.message)")
            #expect(refusal.message.contains("didn't answer in time"), "\(refusal.message)")
            #expect(!refusal.message.contains(".."), "the reason's own period is not doubled: \(refusal.message)")
        }
    }

    @Test func anAccountChangeDuringTheRereadsStillRefusesAtOnce() async throws {
        struct Changed: Error {}
        let request = CloudStartSessionRequest(name: "zoe-core-08", agent: "claude")
        var reads = 0
        await #expect(throws: Changed.self) {
            try await request.requireFreshNamedList(isFresh: { false }, refresh: { reads += 1 },
                                                    check: { if reads > 0 { throw Changed() } }, reread: .init(tries: 2) { _ in })
        }
        #expect(reads == 1)
    }
}

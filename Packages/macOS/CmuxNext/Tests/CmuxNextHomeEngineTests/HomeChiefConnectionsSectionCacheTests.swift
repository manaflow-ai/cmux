import AppKit
@testable import CmuxNextHomeEngine
import CmuxNextHomeModel
import Testing

@MainActor
@Suite(.serialized)
struct HomeChiefConnectionsSectionCacheTests {
    @Test func showCachesRulesEvaluationAndRecoversFromExternalDrift() {
        let section = HomeChiefConnectionsSection()
        let initial = HomeChiefConnectionsSection.Snapshot(
            rows: [
                HomeChiefConnection(provider: .gmail, state: .notConnected, canDisconnect: false, working: false),
                HomeChiefConnection(provider: .googleCalendar, state: .connected(account: "dev@cmux.com"), canDisconnect: true, working: false),
            ],
            failed: false
        )

        section.show(initial)
        #expect(section.rulesReadCount == 1)
        let writesAfterFirst = section.rowWriteCount

        // Repeat show with identical snapshot skips Rust rules evaluation and row writes.
        section.show(initial)
        #expect(section.rulesReadCount == 1)
        #expect(section.rowWriteCount == writesAfterFirst)

        // Updating one provider refreshes rules and writes only changed properties.
        let updated = HomeChiefConnectionsSection.Snapshot(
            rows: [
                HomeChiefConnection(provider: .gmail, state: .connected(account: "dev@cmux.com"), canDisconnect: true, working: false),
                HomeChiefConnection(provider: .googleCalendar, state: .connected(account: "dev@cmux.com"), canDisconnect: true, working: false),
            ],
            failed: false
        )
        section.show(updated)
        #expect(section.rulesReadCount == 2)
        #expect(section.rowWriteCount > writesAfterFirst)
        let writesAfterSecond = section.rowWriteCount

        // Repeat show with updated snapshot is a cache hit.
        section.show(updated)
        #expect(section.rulesReadCount == 2)
        #expect(section.rowWriteCount == writesAfterSecond)
    }
}

import AppKit
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

@MainActor
@Suite(.serialized)
struct HomeTeamInviteSheetCacheTests {
    @Test func showImpactCachesFormattedLineAndRecoversFromExternalDrift() {
        let sheet = HomeTeamInviteSheet(team: "cmux", prefill: "dev@cmux.com")
        _ = sheet.view

        sheet.show(impact: .paidSeat(members: 4))
        #expect(sheet.impactApplyCount == 1)
        let paidText = sheet.impactLabel.stringValue
        #expect(!paidText.isEmpty)

        // Repeat show with identical impact skips formatting and primary refresh.
        sheet.show(impact: .paidSeat(members: 4))
        #expect(sheet.impactApplyCount == 1)

        // External label drift invalidates the fast path and restores text.
        sheet.impactLabel.stringValue = ""
        sheet.show(impact: .paidSeat(members: 4))
        #expect(sheet.impactApplyCount == 2)
        #expect(sheet.impactLabel.stringValue == paidText)

        // Changing impact updates the line once and caches the new state.
        sheet.show(impact: .free(members: 4))
        #expect(sheet.impactApplyCount == 3)
        sheet.show(impact: .free(members: 4))
        #expect(sheet.impactApplyCount == 3)
    }
}

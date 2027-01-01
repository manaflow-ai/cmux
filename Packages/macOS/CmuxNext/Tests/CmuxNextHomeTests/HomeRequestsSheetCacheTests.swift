import AppKit
import CmuxHomeCore
import CmuxNextDesign
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

@MainActor @Suite(.serialized) struct HomeRequestsSheetCacheTests {
    private static func request(_ id: String, inviter: String, preview: String = "hello") -> HomeMessageRequest {
        HomeMessageRequest(
            conversation: ConversationID(id),
            inviter: inviter,
            isGroup: false,
            title: nil,
            preview: preview,
            createdAt: nil,
            trusted: false
        )
    }

    @Test func reusesUnchangedRowsAcrossUpdatesAndInvalidatesOnContentOrFontScaleChange() throws {
        let previousFontSize = DesignSettings.shared.overrides[.chromeFontSize]
        defer { DesignSettings.shared.setOverride(.chromeFontSize, previousFontSize) }

        let r1 = Self.request("conv_pr76_1", inviter: "Alice", preview: "First")
        let r2 = Self.request("conv_pr76_2", inviter: "Bob", preview: "Second")
        let r3 = Self.request("conv_pr76_3", inviter: "Cara", preview: "Third")
        let sheet = HomeRequestsSheet(requests: [r1, r2, r3])
        _ = sheet.view
        #expect(sheet.rowBuildCount == 3)
        #expect(sheet.listView.arrangedSubviews.count == 3)
        #expect(sheet.choiceCount == 9)

        let row1View = try #require(sheet.listView.arrangedSubviews[0])
        let row3View = try #require(sheet.listView.arrangedSubviews[2])

        // Identical update is a no-op.
        sheet.update([r1, r2, r3])
        #expect(sheet.rowBuildCount == 3)
        #expect(sheet.choiceCount == 9)

        // Removing r2 reuses r1 and r3 row views by identity with zero rebuilds and prunes r2 choices.
        sheet.update([r1, r3])
        #expect(sheet.rowBuildCount == 3)
        #expect(sheet.listView.arrangedSubviews.count == 2)
        #expect(sheet.listView.arrangedSubviews[0] === row1View)
        #expect(sheet.listView.arrangedSubviews[1] === row3View)
        #expect(sheet.choiceCount == 6)

        // Mutating r3 rebuilds only r3 while keeping r1 intact and without leaking choices.
        let r3Updated = Self.request("conv_pr76_3", inviter: "Cara", preview: "Updated")
        sheet.update([r1, r3Updated])
        #expect(sheet.rowBuildCount == 4)
        #expect(sheet.listView.arrangedSubviews[0] === row1View)
        #expect(sheet.listView.arrangedSubviews[1] !== row3View)
        #expect(sheet.choiceCount == 6)

        // Transitioning to empty clears choices and reuses the empty label across repeated reloads.
        sheet.update([])
        #expect(sheet.emptyBuildCount == 1)
        #expect(sheet.choiceCount == 0)
        #expect(sheet.listView.arrangedSubviews.count == 1)
        let emptyLabel = try #require(sheet.listView.arrangedSubviews.first)
        sheet.reloadList()
        #expect(sheet.emptyBuildCount == 1)
        #expect(sheet.listView.arrangedSubviews.first === emptyLabel)

        // Returning to non-empty rebuilds rows cleanly; changing font scale invalidates cached rows.
        sheet.update([r1])
        #expect(sheet.rowBuildCount == 5)
        #expect(sheet.choiceCount == 3)
        let builtAfterEmpty = try #require(sheet.listView.arrangedSubviews.first)
        DesignSettings.shared.setOverride(.chromeFontSize, previousFontSize == 18 ? 14 : 18)
        sheet.update([r1])
        #expect(sheet.rowBuildCount == 6)
        #expect(sheet.listView.arrangedSubviews.first !== builtAfterEmpty)
        #expect(sheet.choiceCount == 3)
    }
}

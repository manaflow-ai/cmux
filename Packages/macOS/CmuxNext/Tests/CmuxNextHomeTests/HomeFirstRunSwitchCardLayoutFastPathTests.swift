import AppKit
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

@MainActor @Suite struct HomeFirstRunSwitchCardLayoutFastPathTests {
    @Test func firstRunSwitchCardCachesLayoutKeyAndSkipsNoOpApply() throws {
        let card = HomeFirstRunSwitchCard(frame: NSRect(x: 0, y: 0, width: 320, height: 140))
        let keys = HomeSwitchKeys(
            tabByNumber: "⌃1…9",
            workspaceByNumber: "⌘1…9",
            nextPreviousTab: "⇧⌘[ ⇧⌘]",
            nextPreviousWorkspace: nil,
            focusBackForward: nil,
            desktopConflict: true
        )
        card.apply(keys)
        let initialRowLabel = try #require(card.lineViews.first?.label)
        card.layout()
        let key1 = try #require(card.cachedLayoutKey)

        // Repeating apply with identical HomeSwitchKeys preserves subviews and cachedLayoutKey.
        card.apply(keys)
        #expect(card.lineViews.first?.label === initialRowLabel)
        #expect(card.cachedLayoutKey == key1)

        // Repeating layout with unchanged bounds reuses cachedLayoutKey.
        card.layout()
        #expect(card.cachedLayoutKey == key1)

        // Changing scale invalidates cachedLayoutKey.
        card.applyScale(1.15)
        #expect(card.cachedLayoutKey == nil)
        card.layout()
        #expect(card.cachedLayoutKey?.scale == 1.15)
    }
}

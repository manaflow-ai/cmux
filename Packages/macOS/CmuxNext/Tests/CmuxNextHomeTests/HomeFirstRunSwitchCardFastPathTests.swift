import AppKit
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

@MainActor @Suite struct HomeFirstRunSwitchCardFastPathTests {
    @Test func cachesKeysColorsAndLayoutAndPreservesIdentityAcrossRepeats() throws {
        let card = HomeFirstRunSwitchCard(frame: NSRect(x: 0, y: 0, width: 320, height: 140))
        #expect(card.isHidden)

        let keys = HomeSwitchKeys(
            tabByNumber: "⌃1…9",
            workspaceByNumber: "⌘1…9",
            nextPreviousTab: "⇧⌘[ ⇧⌘]",
            nextPreviousWorkspace: nil,
            focusBackForward: nil,
            desktopConflict: true
        )
        card.apply(keys)
        #expect(!card.isHidden)
        #expect(!card.note.isHidden)
        let firstLabel = try #require(card.lineViews.first?.label)

        // Repeat apply with equal keys reuses existing line views without rebuilding.
        card.apply(keys)
        #expect(card.lineViews.first?.label === firstLabel)

        card.applyColors(primary: .labelColor, tertiary: .tertiaryLabelColor, fill: .windowBackgroundColor, border: .separatorColor)
        let colorState = try #require(card.appliedColorState)
        card.applyColors(primary: .labelColor, tertiary: .tertiaryLabelColor, fill: .windowBackgroundColor, border: .separatorColor)
        #expect(card.appliedColorState == colorState)

        card.layout()
        let layout1 = try #require(card.appliedLayoutKey)
        #expect(layout1.bounds == card.bounds)
        #expect(layout1.lineCount == card.lineViews.count)
        let firstHeaderFrame = card.header.frame

        // Repeat layout at identical bounds keeps cached layout key.
        card.layout()
        #expect(card.appliedLayoutKey == layout1)
        #expect(card.header.frame == firstHeaderFrame)

        // Resizing invalidates layout key and updates layout.
        card.frame = NSRect(x: 0, y: 0, width: 420, height: 160)
        card.layout()
        let layout2 = try #require(card.appliedLayoutKey)
        #expect(layout2.bounds == card.bounds)
        #expect(layout2 != layout1)
    }
}

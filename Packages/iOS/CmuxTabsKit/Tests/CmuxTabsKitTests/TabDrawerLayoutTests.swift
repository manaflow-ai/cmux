import CoreGraphics
import Testing
@testable import CmuxTabsKit

/// The tab drawer's card (`TabDrawerLayout`): out of the chip, nearly screen-wide in portrait, capped
/// and centered in landscape, never past the bottom limit; and which rows become quick buttons.
@Suite struct TabDrawerLayoutTests {
    private let chip = CGRect(x: 141, y: 62, width: 120, height: 42)

    @Test func closedIsTheChip() {
        let layout = TabDrawerLayout(chip: chip, size: CGSize(width: 402, height: 874), bottomLimit: 832, contentHeight: 500)
        #expect(layout.frame(expanded: false) == chip)
    }

    @Test func portraitSpansTheScreen() {
        let card = TabDrawerLayout(chip: chip, size: CGSize(width: 402, height: 874), bottomLimit: 832, contentHeight: 500).card
        #expect(card.minX == TabDrawerLayout.sideMargin)
        #expect(card.width == 402 - 2 * TabDrawerLayout.sideMargin)
        #expect(card.minY == chip.minY - TabDrawerLayout.topLift)
        #expect(card.height == 500)
    }

    @Test func landscapeIsCappedAndCenteredOnTheChip() {
        let chip = CGRect(x: 377, y: 8, width: 120, height: 42)
        let card = TabDrawerLayout(chip: chip, size: CGSize(width: 874, height: 402), bottomLimit: 373, contentHeight: 900).card
        #expect(card.width == TabDrawerLayout.maxWidth)
        #expect(card.midX == chip.midX)
        // A long menu stops at the bottom limit (and scrolls); its top never leaves the screen.
        #expect(card.minY >= 2)
        #expect(card.maxY == 373)
    }

    @Test func aShortMenuIsNeverShorterThanTheChip() {
        let card = TabDrawerLayout(chip: chip, size: CGSize(width: 402, height: 874), bottomLimit: 832, contentHeight: 10).card
        #expect(card.height == chip.height)
    }

    @Test func quickButtonsAreTheFirstShortRows() {
        let groups = [["Show Terminal"], ["Agent Edits", "Files and Artifacts", "Session Info", "Copy…"], ["Close Tab"]]
        let split = TabDrawerLayout.split(groups, title: { $0 }, id: { $0 })
        #expect(split.quick == ["Show Terminal", "Agent Edits", "Session Info"])
        #expect(split.rows == [["Files and Artifacts", "Copy…"], ["Close Tab"]])
    }

    @Test func fewerThanTwoShortRowsKeepsEveryRow() {
        let groups = [["Open the Chat Folder in Terminal"], ["Reveal in Workspaces List", "Rename"]]
        let split = TabDrawerLayout.split(groups, title: { $0 }, id: { $0 })
        #expect(split.quick.isEmpty)
        #expect(split.rows == groups)
    }
}

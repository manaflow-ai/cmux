@testable import CmuxNextTabs
import Testing

/// Lawrence and Leo, 2026-11-28: room kept for another tab's buttons left blank space beside crowded tabs.
@Suite struct TabRowSlotFitTests {
    @Test func roomyRowKeepsTheSlot() { #expect(TabRowSlotFit.base(kept: 120, own: 20, width: 800, tabs: 400) == 120) }
    @Test func crowdedRowGivesTheRoomBack() { #expect(TabRowSlotFit.base(kept: 120, own: 20, width: 800, tabs: 760) == 20) }
    @Test func ownNeedNeverShrinks() { #expect(TabRowSlotFit.base(kept: 20, own: 20, width: 300, tabs: 900) == 20) }
    // Lucas 2026-12-01: crowded tabs beside empty room kept for pins that do not show ("make it more like chromium").
    @Test func crowdedRowGivesHiddenPinRoomBack() { #expect(TabRowSlotFit.base(kept: 110, own: 8, width: 800, tabs: 790) == 8) }
    @Test func crowdedToolbarShrinksToItsShownButtons() { #expect(TabRowSlotFit.toolbar(slot: 20, tools: 110, shown: 8, rowNeed: 0) == 8) }
    @Test func crowdedToolbarBesidePageToolsShrinksToo() { #expect(TabRowSlotFit.toolbar(slot: 28, tools: 110, shown: 8, rowNeed: 20) == 8) }
    @Test func fractionalShownWidthRoundsUp() { #expect(TabRowSlotFit.toolbar(slot: 20, tools: 110, shown: 7.5, rowNeed: 0) == 8) }
    @Test func roomyToolbarKeepsItsRoom() { #expect(TabRowSlotFit.toolbar(slot: 110, tools: 110, shown: 8, rowNeed: 0) == 110) }
    // Leo 2026-12-04: a middle pane's titlebar room sat blank between + and its buttons.
    @Test func middlePaneDropsTitlebarRoom() { #expect(!TabStripView.keepsTitlebarTrailingRoom(paneMaxX: 600, windowWidth: 1400)) }
    @Test func trailingPaneKeepsTitlebarRoom() { #expect(TabStripView.keepsTitlebarTrailingRoom(paneMaxX: 1400, windowWidth: 1400)) }
    @Test func unplacedPaneKeepsTitlebarRoom() { #expect(TabStripView.keepsTitlebarTrailingRoom(paneMaxX: nil, windowWidth: 1400)) }
}

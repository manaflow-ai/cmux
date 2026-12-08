import AppKit
@testable import CmuxNextBridge
@testable import CmuxNextDesign
import Foundation
import Testing

/// A tab dragged between surfaces ticks the trackpad once per new drop slot (`TabDragHapticSlot`): another
/// strip's slot, a sidebar gap, a pane zone. The tear-off follows the pointer with no slot and never ticks.
@MainActor
struct TabDragHapticSlotTests {
    @Test func slotsFollowTheOutcomeAndPointerOnlyOutcomesHaveNone() {
        let strip = UUID()
        #expect(TabDragHapticSlot(.strip(stripID: strip, index: 1, groupID: nil)) != TabDragHapticSlot(.strip(stripID: strip, index: 2, groupID: nil)))
        #expect(TabDragHapticSlot(.strip(stripID: strip, index: 1, groupID: nil)) == TabDragHapticSlot(.strip(stripID: strip, index: 1, groupID: nil)))
        #expect(TabDragHapticSlot(.tearOff(screenPoint: CGPoint(x: 1, y: 2))) == nil)
        #expect(TabDragHapticSlot(TabDragOutcome.moveWindow(screenPoint: .zero)) == nil)
        #expect(TabDragHapticSlot(.moveWorkspaceToNewWindow(screenPoint: .zero)) == nil)
        #expect(TabDragHapticSlot(TabDragOutcome.cancel) == nil)
    }

    @Test func aMoveWithinOneSurfaceAligns_anotherSurfaceChangesLevel() throws {
        let strip = UUID()
        let a = try #require(TabDragHapticSlot(.strip(stripID: strip, index: 0, groupID: nil)))
        let b = try #require(TabDragHapticSlot(.strip(stripID: strip, index: 1, groupID: nil)))
        let other = try #require(TabDragHapticSlot(.strip(stripID: UUID(), index: 0, groupID: nil)))
        let gap = try #require(TabDragHapticSlot(.newWorkspace(groupID: nil, index: 2)))
        let into = try #require(TabDragHapticSlot(.workspace(id: "w")))
        #expect(TabDragHapticSlot.pattern(a, b) == .alignment)
        #expect(TabDragHapticSlot.pattern(gap, into) == .alignment, "both in the sidebar")
        #expect(TabDragHapticSlot.pattern(a, other) == .levelChange)
        #expect(TabDragHapticSlot.pattern(b, gap) == .levelChange)
    }

    @Test func aTearOffBetweenTwoSlotsTicksOnlyForTheSlotChange() {
        var played: [NSHapticFeedbackManager.FeedbackPattern] = []
        var haptics = DragReorderHaptics<TabDragHapticSlot>(pattern: TabDragHapticSlot.pattern) { played.append($0) }
        let strip = UUID()
        haptics.update(TabDragHapticSlot(.strip(stripID: strip, index: 0, groupID: nil)))
        for x in 0..<5 { haptics.update(TabDragHapticSlot(.tearOff(screenPoint: CGPoint(x: x, y: 0)))) }
        haptics.update(TabDragHapticSlot(.strip(stripID: strip, index: 0, groupID: nil)))
        #expect(played.isEmpty, "out and back to the same slot")
        haptics.update(TabDragHapticSlot(.strip(stripID: strip, index: 1, groupID: nil)))
        #expect(played == [.alignment])
    }
}

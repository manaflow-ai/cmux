import AppKit
@testable import CmuxNextBridge
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A tab or workspace dragged between surfaces ticks the trackpad only for a horizontal tab strip's slot
/// or a vertical left-sidebar slot (`TabDragHapticSlot`). Pane splits, columns, docks, pane merges,
/// window drops and tear-offs never tick.
@MainActor
struct TabDragHapticSlotTests {
    @Test func slotsFollowTabStripAndSidebarOutcomesAndPaneOrPointerOutcomesHaveNone() {
        let strip = UUID()
        #expect(TabDragHapticSlot(.strip(stripID: strip, index: 1, groupID: nil)) != TabDragHapticSlot(.strip(stripID: strip, index: 2, groupID: nil)))
        #expect(TabDragHapticSlot(.strip(stripID: strip, index: 1, groupID: nil)) == TabDragHapticSlot(.strip(stripID: strip, index: 1, groupID: nil)))
        // Dragging over panes never ticks.
        #expect(TabDragHapticSlot(.newSplit(paneID: "p1", edge: .right)) == nil)
        #expect(TabDragHapticSlot(.newColumn(screenID: "s1", afterColumnID: "c1")) == nil)
        #expect(TabDragHapticSlot(.newDock(screenID: "s1", edge: "bottom")) == nil)
        #expect(TabDragHapticSlot(.tearOff(screenPoint: CGPoint(x: 1, y: 2))) == nil)
        #expect(TabDragHapticSlot(TabDragOutcome.moveWindow(screenPoint: .zero)) == nil)
        #expect(TabDragHapticSlot(.moveWorkspaceToNewWindow(screenPoint: .zero)) == nil)
        #expect(TabDragHapticSlot(TabDragOutcome.cancel) == nil)
    }

    @Test func workspaceDragOnlyTicksForSidebarSlotsNeverPanes() {
        let pos0 = DropPosition(section: .pinned, index: 0)
        let pos1 = DropPosition(section: .pinned, index: 1)
        let slot0 = TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w1", target: .position(pos0)))
        let slot1 = TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w1", target: .position(pos1)))
        let groupSlot = TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w1", target: .intoGroup(GroupID("g1"))))
        #expect(slot0 != nil)
        #expect(slot1 != nil)
        #expect(slot0 != slot1)
        #expect(groupSlot != nil)
        // Pane merges, beside-pane placement, window body and tear-off stay quiet.
        #expect(TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w1", target: .merge(.newSplit(paneID: "p1", edge: .left)))) == nil)
        #expect(TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w1", target: .merge(.strip(stripID: UUID(), index: 0, groupID: nil)))) == nil)
        #expect(TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w1", target: .beside(.right))) == nil)
        #expect(TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w1", target: .window)) == nil)
        #expect(TabDragHapticSlot(WorkspaceDragOutcome.newWindow(screenPoint: .zero)) == nil)
        #expect(TabDragHapticSlot(WorkspaceDragOutcome.moveWindow(screenPoint: .zero)) == nil)
        #expect(TabDragHapticSlot(WorkspaceDragOutcome.cancel) == nil)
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

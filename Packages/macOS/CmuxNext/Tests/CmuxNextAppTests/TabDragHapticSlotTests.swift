import AppKit
@testable import CmuxNextBridge
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A tab or workspace dragged between surfaces ticks the trackpad only for a vertical left-sidebar slot
/// (`TabDragHapticSlot`). Horizontal tab strips, pane splits, columns, docks, pane merges, window drops
/// and tear-offs never tick.
@MainActor
struct TabDragHapticSlotTests {
    @Test func slotsFollowSidebarOutcomesOnlyAndStripPaneOrPointerOutcomesHaveNone() {
        #expect(TabDragHapticSlot(.newWorkspace(groupID: nil, index: 1)) != TabDragHapticSlot(.newWorkspace(groupID: nil, index: 2)))
        #expect(TabDragHapticSlot(.newWorkspace(groupID: nil, index: 1)) == TabDragHapticSlot(.newWorkspace(groupID: nil, index: 1)))
        #expect(TabDragHapticSlot(.moveWorkspace(groupID: nil, index: 0)) != nil)
        #expect(TabDragHapticSlot(.workspace(id: "w")) != nil)
        // Horizontal tab strips and dragging over panes never tick.
        #expect(TabDragHapticSlot(.strip(stripID: UUID(), index: 1, groupID: nil)) == nil)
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

    @Test func aMoveWithinOneSidebarAligns_anotherWindowSidebarChangesLevel() throws {
        let gap = try #require(TabDragHapticSlot(.newWorkspace(groupID: nil, index: 2)))
        let into = try #require(TabDragHapticSlot(.workspace(id: "w")))
        let win1 = try #require(TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w1", target: .position(DropPosition(section: .pinned, index: 0)))))
        let win2 = try #require(TabDragHapticSlot(WorkspaceDragOutcome.window(id: "w2", target: .position(DropPosition(section: .pinned, index: 0)))))
        #expect(TabDragHapticSlot.pattern(gap, into) == .alignment, "both in the sidebar")
        #expect(TabDragHapticSlot.pattern(win1, win2) == .levelChange, "crossing to another window's sidebar")
    }

    @Test func aTearOffBetweenTwoSidebarSlotsTicksOnlyForTheSlotChange() {
        var played: [NSHapticFeedbackManager.FeedbackPattern] = []
        var haptics = DragReorderHaptics<TabDragHapticSlot>(pattern: TabDragHapticSlot.pattern) { played.append($0) }
        haptics.update(TabDragHapticSlot(.newWorkspace(groupID: nil, index: 0)))
        for x in 0..<5 { haptics.update(TabDragHapticSlot(.tearOff(screenPoint: CGPoint(x: x, y: 0)))) }
        haptics.update(TabDragHapticSlot(.newWorkspace(groupID: nil, index: 0)))
        #expect(played.isEmpty, "out and back to the same slot")
        haptics.update(TabDragHapticSlot(.newWorkspace(groupID: nil, index: 1)))
        #expect(played == [.alignment])
    }
}

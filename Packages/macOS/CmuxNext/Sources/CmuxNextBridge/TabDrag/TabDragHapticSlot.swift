package import AppKit
package import CmuxNextSidebar

/// Where a tab or workspace drag between surfaces would drop (`TabDragSession`), as its trackpad tick reads
/// it (`DragReorderHaptics`): a tab strip's slot (another window's strip, a pane's), a sidebar gap, a pane
/// zone, a workspace. The tear-off and window moves follow the pointer with no slot: they tap nothing.
/// The drag inside its own strip ticks there (`TabStripDrag.haptics`); the session starts where it left off.
package struct TabDragHapticSlot: Hashable {
    /// The surface the slot belongs to (`strip:<id>`, `sidebar`, `split:<pane>`, ...): moving to another one
    /// is the deeper tap.
    package var surface: String
    package var place: String

    package init?(_ outcome: TabDragOutcome) {
        switch outcome {
        case let .strip(stripID, index, groupID):
            (surface, place) = ("strip:\(stripID)", "\(index):\(groupID ?? "")")
        case let .newSplit(paneID, edge):
            (surface, place) = ("split:\(paneID)", "\(edge)")
        case let .newColumn(screenID, afterColumnID):
            (surface, place) = ("column:\(screenID)", afterColumnID)
        case let .newDock(screenID, edge):
            (surface, place) = ("dock:\(screenID)", edge)
        case let .newWorkspace(groupID, index), let .moveWorkspace(groupID, index):
            (surface, place) = ("sidebar", "gap:\(groupID ?? ""):\(index.map(String.init) ?? "")")
        case let .workspace(id):
            (surface, place) = ("sidebar", "into:\(id)")
        case .tearOff, .moveWindow, .moveWorkspaceToNewWindow, .cancel:
            return nil
        }
    }

    package init?(_ outcome: WorkspaceDragOutcome) {
        guard case let .window(id, target) = outcome else { return nil }
        (surface, place) = ("window:\(id)", "\(target)")
    }

    /// `.alignment` within one surface, `.levelChange` onto another one.
    package static func pattern(_ previous: Self, _ next: Self) -> NSHapticFeedbackManager.FeedbackPattern {
        previous.surface == next.surface ? .alignment : .levelChange
    }
}

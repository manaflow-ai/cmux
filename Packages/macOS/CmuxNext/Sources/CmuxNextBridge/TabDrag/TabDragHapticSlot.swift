package import AppKit
package import CmuxNextSidebar

/// Where a tab or workspace drag between surfaces would drop (`TabDragSession`), as its trackpad tick reads
/// it (`DragReorderHaptics`): only a vertical left-sidebar slot ticks. Horizontal tab strips, pane splits,
/// columns, docks, pane merges, tear-offs and window moves tap nothing.
package struct TabDragHapticSlot: Hashable {
    /// The sidebar surface the slot belongs to (`sidebar`, `sidebar:<window>`): moving to another window's
    /// sidebar is the deeper tap.
    package var surface: String
    package var place: String

    package init?(_ outcome: TabDragOutcome) {
        switch outcome {
        case let .newWorkspace(groupID, index), let .moveWorkspace(groupID, index):
            (surface, place) = ("sidebar", "gap:\(groupID ?? ""):\(index.map(String.init) ?? "")")
        case let .workspace(id):
            (surface, place) = ("sidebar", "into:\(id)")
        case .strip, .newSplit, .newColumn, .newDock, .tearOff, .moveWindow, .moveWorkspaceToNewWindow, .cancel:
            return nil
        }
    }

    package init?(_ outcome: WorkspaceDragOutcome) {
        guard case let .window(id, target) = outcome else { return nil }
        switch target {
        case let .position(position):
            (surface, place) = ("sidebar:\(id)", "position:\(position)")
        case let .intoGroup(group):
            (surface, place) = ("sidebar:\(id)", "intoGroup:\(group)")
        case .window, .merge, .beside:
            return nil
        }
    }

    /// `.alignment` within one surface, `.levelChange` onto another one.
    package static func pattern(_ previous: Self, _ next: Self) -> NSHapticFeedbackManager.FeedbackPattern {
        previous.surface == next.surface ? .alignment : .levelChange
    }
}

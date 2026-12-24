#if os(iOS)
@preconcurrency import CmuxMetalListCore
import Foundation

/// The UIKit list's cells animate some of their views whenever a value changes, a change the Mac sent with no
/// transaction included (`WorkspacesList.swift`, SwiftUI's `.animation(_:value:)`):
/// - the whole row on `theme.motion.smooth` when it turns stale or live (`WorkspaceListRow`, `model.isStale`);
/// - the row's content on smooth when it is archived or brought back (`WorkspaceRow`, `workspace.isArchived`);
/// - the pin, icon and title on smooth when it is pinned in its group or unpinned (`workspace.isPinnedInGroup`);
/// - the status mark on `theme.motion.snap` when the status changes (`.animation(snap, value: status)`);
/// - a group header's chevron on smooth as it folds, and the whole header on smooth when the group is archived.
/// An inner scope whose value changed takes its views from an outer one, as SwiftUI's innermost `.animation`. The
/// Metal list animated these only under a transaction, so a Mac's status or pin change showed at once.
/// Reduce Motion: none (`.unlessReduceMotion`; the engine asks nothing then).
extension WorkspacesMetalController {
    /// `theme.motion.smooth` (0.35 s, no bounce) and `theme.motion.snap` (0.25 s, no bounce).
    nonisolated static let smoothPart = ListCurve.spring(ListSpring(response: 0.35, dampingFraction: 1))
    nonisolated static let snapPart = ListCurve.spring(ListSpring(response: 0.25, dampingFraction: 1))

    /// A workspace row's tagged parts (`WorkspacesMetalPresenter.layoutRow`).
    nonisolated static let rowParts: [ListTag] = ["mark", "pin", "icon", .text("title"), "time", "line", "line2"]
    /// A group header's tagged parts (`WorkspacesMetalPresenter.layoutGroup`).
    nonisolated static let headerParts: [ListTag] = ["chevron", .text("title"), "dot", "count"]

    nonisolated static func partMotion(_ old: ListRow, _ new: ListRow) -> [ListTag: ListCurve] {
        guard let before = old.content(as: WorkspacesMetalContent.self)?.body,
              let after = new.content(as: WorkspacesMetalContent.self)?.body else { return [:] }
        switch (before, after) {
        case let (.row(a), .row(b)): return rowMotion(a, b)
        case let (.group(a), .group(b)): return headerMotion(a, b)
        default: return [:]
        }
    }

    nonisolated static func rowMotion(_ a: WorkspacesMetalRow, _ b: WorkspacesMetalRow) -> [ListTag: ListCurve] {
        var parts: [ListTag: ListCurve] = [:]
        if a.isStale != b.isStale || a.glyphOpacity != b.glyphOpacity {
            for tag in rowParts { parts[tag] = smoothPart }
        }
        if a.pinnedInGroup != b.pinnedInGroup {
            for tag: ListTag in ["pin", "icon", .text("title")] { parts[tag] = smoothPart }
        }
        if a.status != b.status { parts["mark"] = snapPart }
        return parts
    }

    nonisolated static func headerMotion(_ a: WorkspacesMetalGroup, _ b: WorkspacesMetalGroup) -> [ListTag: ListCurve] {
        var parts: [ListTag: ListCurve] = [:]
        if a.isArchived != b.isArchived {
            for tag in headerParts { parts[tag] = smoothPart }
        }
        if a.isCollapsed != b.isCollapsed { parts["chevron"] = smoothPart }
        return parts
    }
}
#endif

import AppKit
import CmuxNextDesign
import QuartzCore

/// The one gate for the person's own new row: the workspace they just asked for (Cmd-N) is never faded in, whichever
/// path places its row or tile. Each path still starts a new row as it does (at 0, fading in; a row nobody here asked
/// for keeps that); after a placement the gate shows the person's own row whole in the same transaction, so no fade of
/// it reaches the screen:
/// - the list's apply (`SidebarListView.apply`): a row that opens its slot, one that stands at its slot
///   (`SidebarRegionEnterMotion`), an adopting reload's new rows (`adoptRows`), and the move's fades (`RowMotion`);
/// - a row that scrolls in still opening (`realizeVisibleRows`, `RowMotion.place`);
/// - a block's new tile (`SidebarRegionView.place`).
enum SidebarOwnRowWhole {
    /// `view` at full opacity now, with no opacity animation on its layer (one added this turn never commits).
    static func show(_ view: NSView) {
        if let layer = view.layer {
            for key in layer.animationKeys() ?? [] where (layer.animation(forKey: key) as? CAPropertyAnimation)?.keyPath == "opacity" {
                layer.removeAnimation(forKey: key)
            }
        }
        Motion.withoutAnimation { view.alphaValue = 1 }
    }

    /// Whether `view` fades now (an opacity animation on its layer).
    static func fades(_ view: NSView) -> Bool {
        guard let layer = view.layer else { return false }
        return (layer.animationKeys() ?? []).contains { (layer.animation(forKey: $0) as? CAPropertyAnimation)?.keyPath == "opacity" }
    }
}

extension SidebarListView {
    /// Whether a row new to this apply starts opaque, whether it opens its slot or stands at it: the row a person just
    /// asked for (``SidebarModel/isPersonsOwnNewRow(_:selected:)``: the workspace of their Cmd-N, or the selected one,
    /// while their request is fresh). Under load its fade from 0 kept it barely visible for several refreshes after the
    /// press. A new row nobody here asked for (an agent's, the CLI's) starts at 0 and fades in.
    func startsOpaque(_ key: SidebarRowKey) -> Bool {
        guard case let .workspace(id) = key else { return false }
        return model.isPersonsOwnNewRow(id, selected: key == selectedRowKey || model.activeWorkspaceID == id)
    }

    /// After a placement: the person's own rows that are new to it (`before`: the keys that had a view) or still fade
    /// show whole; a row a drag hides stays hidden. O(realized rows).
    func showOwnRowsWhole(newSince before: Set<SidebarRowKey>) {
        for (key, view) in rowViews where !suppressed.contains(key) && (!before.contains(key) || SidebarOwnRowWhole.fades(view)) {
            if startsOpaque(key) { SidebarOwnRowWhole.show(view) }
        }
    }
}

extension SidebarRegionView {
    /// Whether `view`'s workspace is the person's own new one (Cmd-N): its tile shows whole (`SidebarOwnRowWhole`).
    func isPersonsOwn(_ view: SidebarItemRowView) -> Bool {
        guard let id = view.info.workspace, let model = docList?.model else { return false }
        return model.isPersonsOwnNewRow(id, selected: model.activeWorkspaceID == id)
    }
}

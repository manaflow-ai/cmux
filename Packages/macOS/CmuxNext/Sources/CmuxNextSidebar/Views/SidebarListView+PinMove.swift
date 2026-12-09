import AppKit

/// What one change pins and unpins: a workspace moving between the list (its row) and a block (its pinned tile). Pin
/// and Unpin look the same both ways (`SidebarRegionEnterMotion`): where the workspace leaves it goes at once, where it
/// arrives it stands at its slot and fades in on the one short ease-out, and the rows between only move along the list.
/// Before, an unpinned row was a new workspace to the list: off by default (`ui.animations.newWorkspace`) the whole
/// change snapped, and on it opened from an empty slot on the long `.move` spring while the pinned row faded on it.
/// Lawrence 2026-12-01: "pin animation is bad, esp how it goes from right to left like the pin icon".
struct SidebarPinMove {
    /// The workspaces a block draws as a tile, before this change or after it. The list never draws one of them as a
    /// row as well, so a row this change adds or takes away for one is an unpin or a pin, whichever of the list and the
    /// blocks the model shows first (one reload, or the rows' and the blocks' in turn).
    var tiled: Set<WorkspaceID> = []

    /// `key` is the row of a workspace that is or was a tile: arriving, it is an unpin (it enters at its slot and fades
    /// in); leaving, a pin (its tile fades in in the block, so the row goes at once).
    func moves(_ key: SidebarRowKey) -> Bool {
        if case let .workspace(id) = key { tiled.contains(id) } else { false }
    }
}

extension SidebarListViewComponents {
    /// The workspaces the drawn blocks show as tiles (their regions, before this apply shows the new blocks), the ones
    /// `blocks` shows and the ones the model's top sections hold. Empty for a change that does not animate. A handful of tiles at most.
    func pinMove(animated: Bool) -> SidebarPinMove {
        guard animated else { return SidebarPinMove() }
        var tiled = Set(blocks?.infos.values.compactMap(\.workspace) ?? [])
        for region in blockRegions {
            for view in region.itemViews.values { if let id = view.info.workspace { tiled.insert(id) } }
        }
        // The model's document as well: the rows reload before the view sets the new `blocks`
        // (`SidebarView+Sections`), so a pin's row leaves while neither the drawn regions nor `blocks` show its tile yet.
        // On the document, `sec_pinned` workspaces draw natively as unified list rows (not tiles), so skip `sec_pinned`
        // so Pin/Unpin glides as a normal native list row move.
        for section in model.layout.sections where section.region == .top {
            switch SidebarPinnedState.workspaceRenderMode(for: section.id, usesDocument: model.docDrag != nil) {
            case .unifiedListRows: continue
            case .blockItems: break
            }
            for item in section.items { if let id = model.itemInfo[item.id]?.workspace { tiled.insert(id) } }
        }
        return SidebarPinMove(tiled: tiled)
    }
}

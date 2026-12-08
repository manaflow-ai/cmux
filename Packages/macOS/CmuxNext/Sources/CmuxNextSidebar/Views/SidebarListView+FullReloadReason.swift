import AppKit

// Why a reload laid out every row, counted: `list_reloads_full` and `reload_full@<reason>` in `debug.sidebar_perf`.
// A reload costs the rows that changed when a splice takes the change (`spliceInsertion`, `spliceRemoval`,
// `spliceEdits`, `spliceHeights`) or a kept page shows it; any other reload lays out every listed row and takes every
// row cache again. Each reason below is one rule the list lacks or one state that keeps the splices from a change,
// so the counts over a session say which changes still cost every row. This reads what the splices read and decides
// nothing: no row moves because of it.
//
// The reasons, in the order they are tried:
// - `first_show`: the list's first reload.
// - `drag`, `settling`, `landing`, `external_drop`, `rows_leaving`: a drag or a drop owns the rows.
// - `space_shown`: another space came in and its kept page could not show it.
// - `no_base`: the list shows no full layout of the model a splice could start from (after a drag's look, a page).
// - `metrics`: the row metrics changed since the layout the list shows.
// - no structural set since that layout: `height_with_gap`, `height_with_chats`, `height_refused` (a row's new
//   height the height splice did not take), else `no_change`; `options` when the layout options differ and
//   `selection` when only the active workspace does.
// - more than one structural set since that layout: `held_batch.<kind>` when the change waited for the pointer or a
//   scroll (`holdsModelChange`), else `missed_sets.<kind>`, with the kind of the last set.
// - one structural set since that layout, by its kind (`SidebarSetShape.Kind`): a set the model published a row
//   record for is `patch_after_set` when a row patch came between the set and this reload, `options` when the layout
//   options differ, else `<kind>_refused`; any other set is its kind (`member_move`, `group_shell`, ...), with
//   `.patched` after it when a row patch came between the set and this reload.
extension SidebarListViewComponents {
    /// What the list held when a reload began, read before the reload clears it.
    struct FullReloadEntry {
        /// A model change waited for the pointer to leave the rows or a scroll to end.
        var held: Bool
        /// Another space is coming in (`SidebarSpacePages.entering`).
        var enteringSpace: Bool
        /// Rows changed height since the last reload, and the full layout they change, if the list showed one.
        var heights: (base: (revision: UInt64, options: SidebarLayoutOptions)?, pending: Bool)
    }

    /// Why a reload lays out every row, and the options the shown layout was made with when the reason holds only
    /// under the same options (`name(with:)` reads the reload's own, made once).
    struct FullReloadReason {
        var reason: String
        var base: SidebarLayoutOptions?

        /// The reason's name given the options this reload lays out with (nil under a drag).
        func name(with options: SidebarLayoutOptions?) -> String {
            guard let base, let options else { return reason }
            var (now, then) = (options, base)
            (now.activeWorkspaceID, then.activeWorkspaceID) = (nil, nil)
            if now != then { return "options" }
            return reason == "no_change" && options.activeWorkspaceID != base.activeWorkspaceID ? "selection" : reason
        }
    }

    /// Why this reload lays out every row. Asked only when no splice and no kept page took the change, before the
    /// reload's drag and settle steps change what the splices saw.
    func fullReloadReason(_ entry: FullReloadEntry) -> FullReloadReason {
        SidebarPerfCounters.timed(.reloadReasonNanoseconds) {
            if reloads == 1 { return FullReloadReason(reason: "first_show") }
            if shownDrag != nil { return FullReloadReason(reason: settling != nil && drag == nil ? "settling" : "drag") }
            if landing != nil { return FullReloadReason(reason: "landing") }
            if external != nil { return FullReloadReason(reason: "external_drop") }
            if !leaving.isEmpty { return FullReloadReason(reason: "rows_leaving") }
            if entry.enteringSpace { return FullReloadReason(reason: "space_shown") }
            guard let base = spliceBase ?? entry.heights.base else { return FullReloadReason(reason: "no_base") }
            if let shown = spacePages.shownMetrics, shown != metrics { return FullReloadReason(reason: "metrics") }
            let revision = model.sectionsRevision
            guard base.revision != revision else {
                // No structural set since the layout the list shows.
                guard entry.heights.pending else { return FullReloadReason(reason: "no_change", base: base.options) }
                if displayed.gapY != nil { return FullReloadReason(reason: "height_with_gap") }
                if displayed.pinnedChatsY != nil || displayed.earlierChatsY != nil { return FullReloadReason(reason: "height_with_chats") }
                return FullReloadReason(reason: "height_refused", base: base.options)
            }
            guard let shape = model.lastSetShape, shape.to == revision else { return FullReloadReason(reason: "unknown_set") }
            guard shape.from == base.revision else {
                return FullReloadReason(reason: "\(entry.held ? "held_batch" : "missed_sets").\(shape.kind.rawValue)")
            }
            switch shape.kind {
            case .oneInsert, .oneRemoval, .edits:
                if shape.content != model.contentRevision { return FullReloadReason(reason: "patch_after_set") }
                return FullReloadReason(reason: "\(shape.kind.rawValue)_refused", base: base.options)
            default:
                return FullReloadReason(reason: shape.kind.rawValue + (shape.content != model.contentRevision ? ".patched" : ""))
            }
        }
    }
}

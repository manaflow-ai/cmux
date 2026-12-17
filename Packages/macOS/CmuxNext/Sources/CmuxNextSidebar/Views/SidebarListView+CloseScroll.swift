import AppKit
import CmuxNextDesign
/// Sidebar scroll after a close, create or selection change
/// (plans/cmux-next/close-focus.md): `ListViewportChange.settle` decides the
/// offset; this file only reads geometry and applies it.
extension SidebarListViewComponents {
    /// Applies `layout` keeping what the user sees (the anchor stays put,
    /// rows and offset shift together so nothing jumps), then reveals the
    /// selection (`selectionReveal`) when it changed, or its row when it moved
    /// or was pushed out of view, by anyone (sidebar-focused-visible: the
    /// focused row is always in view); the reveal animates with `Motion`
    /// (instant under Reduce Motion, to a new row, Cmd-N's, cx-evo3q, and when
    /// it is too long to slide, `slides(to:)`) and is the only scroll this
    /// change makes.
    func applyKeepingViewport(_ layout: SidebarLayout, animated: Bool) {
        let active = selectionRevealKey
        let previousActive = revealedActive
        revealedActive = active
        // Read on every reload, so a user's move is used by the structural set that shows it, and only by that one.
        let userMoved = model.takeUserMove()
        guard drag == nil, external == nil, let clip = enclosingScrollView?.contentView,
              case let height = clip.bounds.height, height > 0 else {
            // No viewport yet (init): the first reload with one reveals.
            if (enclosingScrollView?.contentView.bounds.height ?? 0) <= 0 { revealedActive = nil }
            apply(layout, animated: animated)
            return
        }
        // The new list's extent, and the rules for the change to it: they read the rows in view of the shown layout and
        // of `layout` (found by a search), never a copy of every row (826 workspaces: two lists and two id sets per change).
        let past = coveredEnds.bottom
        let after = layout.viewportFrame(height: height, scrollsPast: past)
        let change = displayed.viewportChange(to: layout, height: height, scrollsPast: past)
        if displayed.rows.isEmpty {
            // First rows: show the active workspace, no animation. The clip goes to the reveal first and the rows are
            // realized once, there (REOPEN-F7: applied at offset 0 and then scrolled, a reopened window far down its
            // list built its rows twice before its first frame).
            if let extent = selectionReveal(in: layout, height: height) {
                let target = after.reveal(extent, from: clip.bounds.minY, padding: SidebarLayout.revealPadding)
                if target != clip.bounds.minY {
                    let content = max(layout.totalHeight, height)
                    if frame.height < content { setFrameSize(NSSize(width: frame.width, height: content)) }
                    clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: target))
                    enclosingScrollView?.reflectScrolledClipView(clip)
                }
            }
            apply(layout, animated: false)
            return
        }
        let offset = clip.bounds.minY
        let anchored = change.anchored(offset: offset)
        let delta = anchored - offset
        // Where the reveal ends, decided before anything moves (`settle` reads the layouts and this offset only).
        var target = change.settle(offset: offset, anchored: anchored, focused: previousActive, newFocus: active,
                                   padding: SidebarLayout.revealPadding, userMoved: userMoved,
                                   extent: selectionReveal(in: layout, height: height))
        // A workspace new to the model (Cmd-N). A known one the selection lists again (a
        // Done row out of its fold, Cmd-1…9) is a move like any other: it opens in its gap while the list slides (a
        // reveal too long to slide jumps, and the row stands whole where it lands, as below).
        let toNewRow = active.map { displayed.row(for: $0) == nil && layout.row(for: $0) != nil && isNewToModel($0) } ?? false
        // A user action (e.g. unpinning a workspace to the top of the unpinned list) while the list is already at its
        // top: keep offset at 0 so the newly entered top workspace shows at the top instead of being anchored above the
        // fold.
        let enteredTop = offset <= 0.25 && model.followsUserIntent
            && layout.rows.first(where: { if case .workspace = $0.key { true } else { false } })
                .map { displayed.row(for: $0.key) == nil } == true
        if enteredTop, abs(target - anchored) <= 0.25 { target = offset }
        // Cmd-N (Lawrence 2026-10-28, sidebar-burst-motion.md): a new row the reveal shows where the list already is
        // (the list at its top, the row inserted there) needs no scroll at all. The anchor shift would move the rows
        // and the offset down together and the reveal would jump back in one frame, so the rows below would stand in
        // their new slots at once and the new row would grow from nothing in a gap already open: an empty slot. Kept
        // at the offset instead, the rows below make room by the new row motion while the row opens above them. A
        // reveal that does scroll to a new row (the list scrolled away) jumps there, and the row is in its slot,
        // whole, in that frame (``apply(_:animated:newRowsInPlace:)``).
        let keepsOffset = (toNewRow || enteredTop) && abs(target - offset) <= 0.25
        if abs(delta) > 0.25, !keepsOffset {
            RowMotion.shift(self, by: delta) // closing rows too; nothing draws until the offset moves with them
            Motion.withoutAnimation {
                // Rows and the offset move together: no visible change yet.
                if frame.height < after.content { setFrameSize(NSSize(width: frame.width, height: after.content)) }
                decorations.shift(by: delta)
                groupLineViews.shift(by: delta)
                chatHistory.shift(by: delta)
                // Rows are realized by `apply` from the new layout, not from
                // the old one while the offset moves.
                isShiftingViewport = true
                scrollClip(to: anchored, animated: false)
                isShiftingViewport = false
            }
        }
        // A reload with no motion (a launch's restore; a held change released, a settle) jumps to the reveal in the frame it
        // commits: the clip goes there first and apply realizes the rows once, around it (REOPEN-F7: applied at the
        // anchor and then jumped, a reopened window far down its list built its rows twice before its first frame).
        // A Cmd-N row is new to a list that shows workspace rows already; the launch's restored rows are all new to a list
        // that shows none yet (only its section's header), so they jump too.
        // So does a reload with motion whose reveal is too long to slide (`slides(to:)`). No row in sight stays in
        // sight, so no row has a place on screen to move from: the rows stand in their slots where the list lands, with
        // no motion. Applied with motion and then jumped, a row the reload moved with the selection (Move to Top, a
        // sort) crossed the list on its spring after the list was there, its slot empty meanwhile, and a row the
        // reload listed again opened from nothing in a gap already open.
        let firstWorkspaceRows = toNewRow && !displayed.rows.contains { if case .workspace = $0.key { true } else { false } }
        let tooFar = animated && !slides(to: target)
        let jumps = (!animated || tooFar) && (!toNewRow || firstWorkspaceRows) && abs(target - clip.bounds.minY) > 0.25
        if jumps {
            if frame.height < after.content { setFrameSize(NSSize(width: frame.width, height: after.content)) }
            isShiftingViewport = true
            if animated {
                enclosingScrollView?.jumpContent(toY: target) // a reveal's slide still under way ends here
            } else {
                clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: target))
                enclosingScrollView?.reflectScrolledClipView(clip)
            }
            isShiftingViewport = false
        }
        apply(layout, animated: animated && !jumps,
              newRowsInPlace: toNewRow && !keepsOffset && abs(target - clip.bounds.minY) > 0.25)
        if abs(target - clip.bounds.minY) > 0.25 { scrollClip(to: target, animated: animated && !toNewRow) }
        // The jump ends as the instant scroll it replaces did: the old viewport's rows park, a group editor follows, the
        // hover follows the scroll. Apply already realized the rows in view, so this makes no row view.
        if jumps { realizeVisibleRows() }
    }

    /// Whether `key` stands for something the model did not hold at the last apply (`appliedSections`): a workspace
    /// row only when the workspace is new; any other row as before.
    private func isNewToModel(_ key: SidebarRowKey) -> Bool {
        guard case let .workspace(id) = key else { return true }
        // A spliced row is a row its set added to the model, which listed its workspace nowhere (`spliceInsertion`,
        // `spliceEdits`).
        if splice?.inserted.contains(key) == true { return true }
        return !appliedSections.contains { $0.workspaces.contains { $0.id == id } }
    }

    /// What covers the clip's rows at its ends (sidebar-follows-selection): at the top the band the traffic lights mask
    /// while the list is scrolled (`stickyTopInset`, the minimal titlebar), at the bottom the Needs You tray, which
    /// draws over the list and gives the scroll view a bottom content inset to scroll past (`layoutNeedsYou`). A row
    /// under either is not in view, though it is in the clip.
    var coveredEnds: (top: CGFloat, bottom: CGFloat) {
        (max(0, stickyTopInset), max(0, enclosingScrollView?.contentInsets.bottom ?? 0))
    }

    /// The identity a reveal tracks for the selection: its workspace, group or
    /// item (a top item the list draws in a block too). Every entrypoint that
    /// selects (Cmd-1…9, Cmd-Ctrl-[ / ], the palette, the CLI, a click) changes
    /// `model.selectedItem`, so all of them reveal through this one key.
    var selectionRevealKey: SidebarRowKey? {
        switch model.selectedItem {
        case let .workspace(id)?: .workspace(id)
        case let .group(id)?: .group(id)
        case let .topItem(id)?: .item(id.rawValue)
        case nil: nil
        }
    }

    /// What revealing the selection shows in `layout` (a viewport `height`
    /// tall): the row that stands for it, or its item inside a block row, with
    /// the context `SidebarLayout.revealExtent` adds (the header above it, the
    /// list's top when only top items draw before it: Home, the App Store, the
    /// first workspace under them, as `SidebarItemOrder.revealsTop`, #22253).
    /// A top item the band above the list draws reveals the list's top alone.
    /// Read from the drawn rows only: never the whole item order (a space
    /// switch with 500 workspaces). Nil when the list shows nothing for it, and for a workspace a collapsed group
    /// hides: its row is not drawn, so the list stays where it is (only Reveal Workspace in Sidebar opens the group).
    ///
    /// The extent reaches past the row by what covers the clip's ends (`coveredEnds`), so every reveal that reads it
    /// (a selection change by any path, the list's first viewport, Cmd-`n` again) shows the row clear of the
    /// traffic lights' mask and the Needs You tray, never under them (sidebar-follows-selection).
    func selectionReveal(in layout: SidebarLayout, height: CGFloat) -> ListViewport<SidebarRowKey>.Item? {
        guard let id = selectionRevealKey else { return nil }
        let covered = coveredEnds
        // Room above it for the header that sticks over its group (`SidebarListView+StickyHeader`).
        if let extent = listedReveal(id, in: layout, height: max(0, height - covered.top - covered.bottom)) {
            let clear = revealClearOfStuckHeader(extent, in: layout)
            return .init(id: clear.id, start: clear.start - covered.top, length: clear.length + covered.top + covered.bottom)
        }
        // A top item the band above the list draws: the list shows its top (#22253).
        if case .topItem? = model.selectedItem { return .init(id: id, start: 0, length: 0) }
        return nil
    }

    /// `selectionReveal`'s row or block item, as the list draws it.
    private func listedReveal(_ id: SidebarRowKey, in layout: SidebarLayout, height: CGFloat) -> ListViewport<SidebarRowKey>.Item? {
        // A workspace with no row of its own (a collapsed group hides it) scrolls nothing: the header that stands
        // for it (`selectedRowKey`) is not the selection, and a selection the list cannot show moves no row.
        if case let .workspace(hidden)? = model.selectedItem, layout.row(for: .workspace(hidden)) == nil { return nil }
        if let key = layout.selectedRowKey(for: model.selectedItem, in: model.sections) {
            return layout.revealExtent(id: id, row: key, height: height)
        }
        guard case let .topItem(item)? = model.selectedItem, let blocks,
              let section = blocks.sections.first(where: { $0.value.items.contains { $0.id == item } })?.key,
              let row = layout.row(for: .block(section)) else { return nil }
        // The block's region lays out at the row's origin (`SidebarBlockRowView`).
        let frame = blockContent(section, includeGap: false).flatMap { content in
            SidebarRegionView.layout(of: content, width: bounds.width, memo: regionLayouts).rows.first { $0.kind.itemID == item }?.frame
        }
        return layout.revealExtent(id: id, row: .block(section), span: frame.map { (row.y + $0.minY, $0.height) }, height: height)
    }
    /// Scrolls the list to `y`: the one scroll of a selection's reveal, a reload's reveal and Reveal Workspace in
    /// Sidebar. With `animated` it slides (`Motion.move`) while a row in sight stays in sight; a scroll as long as the
    /// rows in sight, or longer, jumps in this turn (`slides(to:)`).
    func scrollClip(to y: CGFloat, animated: Bool) {
        guard let scroll = enclosingScrollView else { return }
        let realize: @MainActor () -> Void = { [weak self] in self?.realizeVisibleRows() }
        guard animated, !slides(to: y) else { return scroll.scrollContent(toY: y, animated: animated, moved: realize) }
        // A row still opening where the jump lands stands whole in its slot, as a new row does after a reveal's jump
        // (`apply(_:animated:newRowsInPlace:)`): its gap is open there already, and a row growing from nothing in it
        // shows an empty slot (Reveal Workspace in Sidebar after it opened a fold).
        settleOpenings()
        scroll.jumpContent(toY: y)
        realize()
    }

    /// Whether an animated scroll of the list to `y` slides (`SidebarLayout.slides`): it is shorter than the rows in
    /// sight, the clip less what covers its ends (`coveredEnds`). No clip, or one with no height: it does not.
    func slides(to y: CGFloat) -> Bool {
        guard let clip = enclosingScrollView?.contentView else { return false }
        let covered = coveredEnds
        return SidebarLayout.slides(from: clip.bounds.minY, to: y, height: clip.bounds.height - covered.top - covered.bottom)
    }
}

private extension SidebarRegionRow.Kind {
    /// The item this region row draws, if any.
    var itemID: LayoutItemID? {
        switch self {
        case let .item(id, _), let .tile(id, _), let .chip(id, _): id
        case .header, .app: nil
        }
    }
}

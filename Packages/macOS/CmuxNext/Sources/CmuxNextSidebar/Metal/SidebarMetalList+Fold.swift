import AppKit
import CmuxMetalList
import CmuxMetalListCore
import CmuxNextDesign
import QuartzCore

/// What the list knows of a change's motion as it makes it, for the snapshot that shows it (`applySnapshot`): today's
/// row views move on it, so the Metal rows move on the same curves, from the same begin time.
struct SidebarMetalChange {
    /// A group's fold: its header, the slot under it (list coordinates) and which way it goes.
    struct Fold {
        var header: SidebarRowKey
        var collapsing: Bool
        var slot: CGRect
        /// The slot's top below the header row's top (the header view's bottom edge).
        var top: CGFloat
    }

    /// When the change was made: its springs start then (or at the batch begin the row views took, if later).
    var noted: CFTimeInterval?
    /// The change's own animation (a fold from another client lands in one step); nil: the flush's.
    var animated: Bool?
    var fold: Fold?
    /// A new workspace row's motion and travel (`SidebarListView.apply`).
    var insert: SidebarInsertMotion?
    var travel: CGFloat?
    /// The layout before an apply: where rows the Metal list did not hold were.
    var former: SidebarLayout?
    /// The begin time of the last change taken (tests read it to sample the same instants as the row views).
    var lastBegin: CFTimeInterval?
}

// A group's fold, an insert and a removal move the Metal rows as today's row views move (`SidebarListView+Fold`,
// `RowMotion`): the list tells the Metal list what the change is as it makes it, and the snapshot that shows the change
// carries it to the engine (`ListApplyOptions`). A landing card shows its refilled slot in the frame the card goes.
extension SidebarMetalList {
    /// Group `header`'s fold (`applyFold`): `slot` is the rect under the header that the fold closes or opens (nil when
    /// nothing changed height), `animated` whether today's rows move (another client's fold lands in one step).
    func folding(header: SidebarRow?, collapsing: Bool, slot: NSRect?, animated: Bool) {
        let last = change.lastBegin
        change = SidebarMetalChange(noted: CACurrentMediaTime(), animated: animated, lastBegin: last)
        guard let header, let slot, slot.height > 0 else { return }
        change.fold = SidebarMetalChange.Fold(header: header.key, collapsing: collapsing, slot: slot, top: slot.minY - header.y)
    }

    /// An apply (`SidebarListView.apply`) from `old`, with the new workspace row's motion (`sidebar.insertMotion`) and how
    /// far the rows travel; nil for any other change, which moves on `.move` over the whole distance.
    func applying(from old: SidebarLayout, insert: SidebarInsertMotion?, travel: CGFloat?) {
        let last = change.lastBegin
        change = SidebarMetalChange(noted: CACurrentMediaTime(), insert: insert, travel: travel, former: old, lastBegin: last)
    }

    /// Hands `snapshot` (the held rows of `layout`) to the engine with the change's motion, and starts its frames.
    func apply(_ snapshot: ListSnapshot, of layout: SidebarLayout, in list: SidebarListView, animated: Bool) {
        let engine = view.engine
        let taken = change
        change = SidebarMetalChange(lastBegin: change.lastBegin)
        let now = CACurrentMediaTime()
        // The row views' springs begin after their frames are written (`SidebarDragSpring.move`): the same change's
        // batch, when one ran since the change was noted, is the begin to share.
        var begin = taken.noted ?? now
        if let batch = SidebarDragSpring.lastBatchBegin, batch >= begin, batch <= now { begin = batch }
        change.lastBegin = begin
        engine.motion = SidebarMetalMotion.motion(in: list.window, insert: taken.insert, travel: taken.travel)
        var options = ListApplyOptions(begin: begin)
        // The rows above the held ones stand in the top inset, the rows below in the bottom one: the held rows are at the
        // layout's y and the scroll range is the list's. Set inside the apply, after the old rows' places are read.
        options.insets = (Double(held.top), Double(max(0, layout.totalHeight - held.bottom)))
        if let fold = taken.fold {
            options.fold = ListFold(headerID: SidebarMetalRow.id(fold.header), collapsing: fold.collapsing,
                                    slotHeight: Double(fold.slot.height), top: Double(fold.top),
                                    memberFade: fold.collapsing ? SidebarMetalMotion.foldFadeOut : SidebarMetalMotion.curve(.move))
        }
        options.formerTops = formerTops(of: layout, taken)
        options.laterTops = laterTops(of: layout, snapshot, taken)
        // Primitives (a chevron) still step from the engine's clock: it starts at now, as `MetalListView.apply` does.
        engine.advance(to: now)
        engine.apply(snapshot, animated: animated && (taken.animated ?? true), options: options)
        view.setNeedsRedraw()
    }

    /// Where the held rows the engine did not hold were before the change (list coordinates): from the layout before an
    /// apply, or moved by a fold's height below its slot. They move from there as the row views do, not fade in.
    private func formerTops(of layout: SidebarLayout, _ taken: SidebarMetalChange) -> [String: Double] {
        guard taken.former != nil || taken.fold != nil else { return [:] }
        let engine = view.engine
        var tops: [String: Double] = [:]
        for index in held.rows where index < layout.rows.count {
            let row = layout.rows[index]
            let id = SidebarMetalRow.id(row.key)
            guard engine.index(of: id) == nil else { continue }
            if let former = taken.former {
                if let was = former.row(for: row.key) { tops[id] = Double(was.y) }
            } else if let fold = taken.fold {
                // Rows past the slot moved by its height; the rows in it are the fold's own.
                if fold.collapsing, row.y >= fold.slot.minY {
                    tops[id] = Double(row.y + fold.slot.height)
                } else if !fold.collapsing, row.y >= fold.slot.maxY {
                    tops[id] = Double(row.y - fold.slot.height)
                }
            }
        }
        return tops
    }

    /// Where the rows the engine held and `snapshot` leaves out stand now, when the layout still lists them (the change
    /// pushed them out of the held window): they move there as their views do, rather than leave.
    private func laterTops(of layout: SidebarLayout, _ snapshot: ListSnapshot, _ taken: SidebarMetalChange) -> [String: Double] {
        guard taken.former != nil || taken.fold != nil else { return [:] }
        var shown = Set<String>()
        for section in snapshot.sections { for row in section.rows { shown.insert(row.id) } }
        var tops: [String: Double] = [:]
        for item in view.engine.items where !shown.contains(item.row.id) {
            guard let key = item.row.content(as: SidebarMetalRow.self)?.key, let row = layout.row(for: key) else { continue }
            tops[item.row.id] = Double(row.y)
        }
        return tops
    }

    // MARK: Landing

    /// A dropped card left its slot (`finishLand`): the rows it held show in this turn and a frame draws now, so the slot
    /// refills in the frame the card goes, not one frame after it at the display link's next tick.
    func landed(showing keys: [SidebarRowKey]) {
        rowsChanged(keys.map(Optional.some))
        statesChanged()
        flush()
        drawNow()
    }

    /// Draws a frame now (when one is due) and waits for it to be handed over, in this turn: a frame on the render
    /// queue could otherwise land after the turn's commit took the card away.
    func drawNow() {
        guard let layer = view.layer as? CAMetalLayer else { return }
        view.surface.drawIfNeeded(layer: layer, now: max(view.engine.now, CACurrentMediaTime()), synchronously: true)
    }
}

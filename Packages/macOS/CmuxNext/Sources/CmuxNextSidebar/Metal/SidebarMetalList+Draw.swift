import AppKit
import CmuxMetalListCore
import CmuxNextDesign
import CmuxNextWakeups
import QuartzCore

// Drawing one Metal row: a row view of the row's class, configured by the list's own `configure` for the row now (its
// content, hover, selection, drop target, focus ring, in the list's appearance and theme), laid out and displayed by
// AppKit, then read into the Metal list's primitives (`SidebarMetalLayerCompiler`). The group lines that cross the row's
// slot draw from a `GroupLineView` the same way: blocks and guides under the row, rails over it.
extension SidebarMetalList {
    func draw(_ metal: SidebarMetalRow, into builder: inout ListDisplayBuilder) {
        guard let list, !leavesSlot(metal.key, in: list), let row = list.displayed.row(for: metal.key) else { return }
        counters.rowsDrawn += 1
        let started = CACurrentMediaTime()
        rowStages = (0, 0, 0)
        defer {
            let ms = (CACurrentMediaTime() - started) * 1_000
            counters.drawMs += ms
            if ms > counters.drawMsMax {
                counters.drawMsMax = ms
                (counters.drawMaxConfigureMs, counters.drawMaxSettleMs, counters.drawMaxCompileMs) = rowStages
            }
        }
        Self.joinTurnTransaction()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // The row's frames read the list's row geometry once: each `frame(for:)` outside a pass built it from the
        // design's values, and a template lookup asked it of every template of the row's class (n5000 over-list fling
        // on cmux19 under `sample`: 1,077 samples in `frame(for:)`, CPU p95 old 13.3 ms, Metal 44.1).
        list.withRowGeometry { drawSlot(metal, row: row, in: list, into: &builder) }
    }

    private func drawSlot(_ metal: SidebarMetalRow, row: SidebarRow, in list: SidebarListView,
                          into builder: inout ListDisplayBuilder) {
        let slot = CGRect(x: 0, y: 0, width: builder.context.width, height: metal.slot)
        // A live row draws no look: it says each time it draws whether it still moves (`liveRows`). Nor does a kept row
        // whose own view moved, once (`redrawsFresh`).
        let fresh = redrawsFresh.remove(row.key) != nil
        let lit = isLit(row.key, in: list)
        var look = fresh || lit ? nil : look(of: metal, row: row, in: list, context: builder.context)
        if let kept = look, liveRows.contains(row.key) {
            // A row its own view drew only while lit (the hover a fling carried past, a released button) replays its
            // kept look once that view is still: a kept look was recorded from a template with nothing moving, for
            // these same inputs. Laid out again, each row a fling carried out from under a still pointer cost a
            // template, as the row it carried in did before its own view drew it.
            if litRows.contains(row.key), looks.recording(for: kept) != nil, ownViewIsStill(row.key, in: list) {
                noteLive(row.key, until: nil)
            } else {
                look = nil
            }
        }
        builder.clip(slot) { b in
            if let look, let recording = looks.recording(for: look) {
                b.replay(recording)
                counters.looksReplayed += 1
                drawnInputs[row.key] = inputs(of: row.key, in: list)
                return
            }
            var drawn = RowDraw.still
            let recording = b.record { b in
                for slice in metal.lines where !slice.line.drawsOverRows { drawLine(slice, into: &b) }
                drawn = drawRow(row, in: list, into: &b)
                for slice in metal.lines where slice.line.drawsOverRows { drawLine(slice, into: &b) }
            }
            // Only a still row's drawing is its look: a live one drawn here stands in for its view for a turn or two.
            if let look, drawn == .still {
                looks.keep(recording, for: look)
                counters.looksRecorded += 1
            }
        }
    }

    /// Draws the rows the next frame shows now, before the turn's commit (`flushObserver`): a row changed or scrolled in
    /// lays its template out in the turn that changed it and commits with the list's own views, as today's row views do.
    /// Drawn in the display link's tick, the templates changed in a turn of their own, and AppKit laid out, displayed and
    /// walked the window's layers a second time each frame (n500 stream on cmux19: its display cycle 1,114 samples
    /// against 465 for today's views; CPU p95 old 5.2 ms, Metal 11.7).
    func drawAhead() {
        stockSparesWhenIdle()
        // One owner per slot in every commit: a row view something showed since the last flush (a dequeue, a reload)
        // hides before this turn's commit, whether or not the Metal list draws this turn. Regression: a flush runs only
        // when something is due, so a settled selected row's view that showed again stayed over the row the Metal list
        // drew (a row drawn twice).
        if let list { hideRowViews(list) }
        guard view.surface.wantsFrame else { return }
        matchOverscan()
        counters.rowsDrawnAhead += view.engine.layOutVisible()
        // A row that turned live or stopped: its view shows or hides in this turn, with the rows drawn.
        if liveChanged { flush() }
        presentDueFrame()
    }

    /// Draws the frame this turn's changes made due (a scroll, a changed row) and presents it with the turn's commit,
    /// so the Metal rows and the list's own views (the hovered and live rows, the stuck header, the blocks, the card)
    /// reach the screen in the same update. Drawn at the display link's next tick and presented by its command buffer,
    /// the Metal rows showed a frame apart from the views (r19, n5000 fling under a still pointer: a slot left empty and
    /// a row drawn twice). Motion between changes still draws at the tick. Not with the render thread, whose frames
    /// present on their own.
    ///
    /// Every main-thread frame draws here, once per turn (`MetalListView.drawsAtTurnEnd`): the display link's tick only
    /// notes a frame due. Drawn at the tick too, a frame took a drawable in the tick's turn, and the scroll's turn found
    /// every drawable in use (`ListDrawableGate`) and left its frame for the next tick, while the commit moved the views:
    /// r20 n5000 over-list fling on cmux23 showed the hovered and live rows' views about 100 pt from the Metal rows,
    /// rows over each other and empty slots. A turn that moved a shown view's rows takes its drawable whatever the gate.
    func presentDueFrame(inCycle: Bool = false) {
        guard view.surface.presentsWithTransaction, view.engine.needsDisplay || view.hasDueTick, view.window != nil else { return }
        let deferred = view.surface.framesDeferred
        if view.drawDueFrame(waitsForDrawable: viewsMoveApart()) {
            counters.framesWithCommit += 1
            if view.surface.framesDeferred > deferred {
                if viewShows() { counters.deferredWithView += 1 }
            } else if inCycle {
                counters.framesInCycle += 1
            } else {
                counters.framesAtTurnEnd += 1
            }
        }
    }

    /// Whether one of the list's own row views shows (a hovered or live row, the stuck header, a block).
    func viewShows() -> Bool {
        list?.rowViews.values.contains { !$0.isHidden && $0.layer?.isHidden == false } ?? false
    }

    /// Whether this turn's frame is at another scroll offset than the frame on screen while one of the list's own
    /// views shows (a hovered or live row, the stuck header, a block) on a window in sight: left for a later tick, the
    /// commit would show that view apart from the Metal rows. In sight as the app's frame loops judge it
    /// (`FrameScheduler.windowIsOutOfSight`): the window's raw occlusion state says nothing visible for a window shown a
    /// moment ago (a display step's window: 4 of 27 fling commits still showed the views 100 pt from the rows).
    func viewsMoveApart() -> Bool {
        guard list != nil, let window = view.window, view.engine.offset != view.engine.lastFrame.offset,
              !FrameScheduler.windowIsOutOfSight(window), viewShows() else { return false }
        if !window.occlusionState.contains(.visible) { counters.occlusionMisses += 1 }
        return true
    }

    /// The Metal rows lay out as far past the clip as the list realizes its row views (`SidebarStyle.overscan`, three
    /// rows), not the engine's half a viewport: a row changed past that lays out when it scrolls near, as a row view is
    /// made then. Half a viewport each side laid out 1.45 times the rows a streamed change touched (n500 stream on
    /// cmux19, CPU p95 old 3.6 ms, Metal 7.2). No frame draws a row blank for it: a frame lays out any visible row it lacks.
    func matchOverscan() {
        guard let height = list?.enclosingScrollView?.contentView.bounds.height, height > 0 else { return }
        let fraction = Double(SidebarStyle.overscan / height)
        if view.engine.overscan != fraction { view.engine.overscan = fraction }
    }

    /// How a row drew: still (its drawing is its look), live and left to its own view, or live and drawn here because
    /// its view is not shown whole at its slot (`viewOwns`).
    enum RowDraw { case still, leftToView, liveDrawnHere }

    /// Draws `row` from its template, unless it is live (`liveUntil`, `isLit`) and its own view shows it now.
    ///
    /// One owner per slot, checked in the turn: a live row's slot is left to its view only when that view is in the
    /// list, shown, opaque and at the slot (`viewOwns`); otherwise the row draws here, its spinner on the GPU, and its
    /// view stays hidden (`hideRowViews`) until a flush finds it ready (`handBackToViews`). Regression: a spinning row
    /// whose group folded and opened came back with no view that showed, and the Metal list, taking the row as its
    /// view's, left an empty slot that stayed (r20, n50 collapse on cmux23).
    private func drawRow(_ row: SidebarRow, in list: SidebarListView, into b: inout ListDisplayBuilder) -> RowDraw {
        // A row its own view draws (lit controls, the hover): no template is laid out for it while that view shows it.
        let lit = isLit(row.key, in: list)
        if lit {
            noteLive(row.key, until: .infinity)
            litRows.insert(row.key)
            counters.spinnerRows += 1
            if leaveToView(row, in: list) { return .leftToView }
        } else {
            litRows.remove(row.key)
        }
        let view = template(for: row.key, in: list)
        let frame = list.frame(for: row)
        if view.frame.size != frame.size { view.frame = CGRect(origin: .zero, size: frame.size) }
        view.targetSize = frame.size
        // A hover that a scroll moved shows at once, with no marquee or synchronous layout (`hoverChanged`), as on the
        // list's views, which take it inside the scroll's tick. The fling over the list started a marquee on every row
        // the hover crossed (n5000 over-list fling: 469 samples in `hoverChanged`, CPU p95 old 6.9 ms, Metal 10.3).
        var mark = CACurrentMediaTime()
        func stage() -> Double {
            let now = CACurrentMediaTime()
            defer { mark = now }
            return (now - mark) * 1_000
        }
        let followed = list.hoverFollowsScroll
        list.hoverFollowsScroll = followed || list.hoverSetByScroll
        list.configure(view, row: row, animated: false)
        list.hoverFollowsScroll = followed
        drawnInputs[row.key] = inputs(of: row.key, in: list)
        if drawnListInputs == nil { drawnListInputs = listInputs(list) }
        // The rename field draws the title over the row (`SidebarInlineRename`): the row's own title hides meanwhile.
        view.setTitleHidden(list.inlineRename.session?.key == row.key)
        rowStages.configure += stage()
        Self.settle(view)
        rowStages.settle += stage()
        var live = lit
        if !lit {
            let until = liveUntil(row.key, template: view, in: list, now: CACurrentMediaTime())
            noteLive(row.key, until: until)
            if until != nil {
                live = true
                counters.spinnerRows += 1
                if leaveToView(row, in: list) { return .leftToView }
            }
        }
        if !live, drawnByMetal.remove(row.key) != nil { ownersChanged() }
        var compiler = SidebarMetalLayerCompiler(origin: CGPoint(x: frame.minX, y: frame.minY - row.y),
                                                 scale: b.context.scale, images: images)
        compiler.compile(view, into: &b)
        rowStages.compile += stage()
        tally(compiler)
        return live ? .liveDrawnHere : .still
    }

    /// Whether live `row` is left to its own view (`viewOwns`); if not, it is marked drawn here, so its view hides.
    private func leaveToView(_ row: SidebarRow, in list: SidebarListView) -> Bool {
        if viewOwns(row, in: list) {
            if drawnByMetal.remove(row.key) != nil { ownersChanged() }
            return true
        }
        if drawnByMetal.insert(row.key).inserted { ownersChanged() }
        counters.liveFallbacks += 1
        return false
    }

    /// A group line slice drawn as it was before (a row beside it changed, not the line) replays what it drew then: the
    /// line view laid out and displayed again in full for every row that changed (`needsDisplay`), 11% of the Metal
    /// rows' drawing in the n500 stream profile on cmux19.
    private func drawLine(_ slice: SidebarMetalLineSlice, into b: inout ListDisplayBuilder) {
        var hasher = Hasher()
        hasher.combine(slice)
        hasher.combine(list?.effectiveAppearance.name.rawValue)
        hasher.combine(b.context.appearance)
        hasher.combine(b.context.scale)
        let look = hasher.finalize()
        if let recording = lineLooks.recording(for: look) {
            b.replay(recording)
            counters.linesReplayed += 1
            return
        }
        let recording = b.record { drawLineNow(slice, into: &$0) }
        lineLooks.keep(recording, for: look)
    }

    private func drawLineNow(_ slice: SidebarMetalLineSlice, into b: inout ListDisplayBuilder) {
        let view = lineTemplate
        if view.superview !== shelf { shelf.addSubview(view) }
        if view.frame.size != slice.frame.size { view.frame = CGRect(origin: .zero, size: slice.frame.size) }
        // `SidebarGroupLineViews.show(_:on:)`.
        view.isBlock = slice.isBlock
        view.color = slice.color
        view.background = slice.background
        view.strength = SidebarGroupLine.opacity(level: slice.level)
        view.needsLayout = true
        view.needsDisplay = true
        Self.settle(view)
        var compiler = SidebarMetalLayerCompiler(origin: slice.frame.origin, scale: b.context.scale, images: images)
        compiler.compile(view, into: &b)
        counters.linesDrawn += 1
        tally(compiler)
    }

    private func tally(_ compiler: SidebarMetalLayerCompiler) {
        counters.rects += compiler.rects
        counters.texts += compiler.texts
        counters.pictures += compiler.pictures
        counters.spinners += compiler.spinners
        counters.dropped += compiler.dropped
    }

    /// `key`'s template (`SidebarMetalTemplates`), standing for `key` now (its callbacks too, as a dequeued view's).
    func template(for key: SidebarRowKey, in list: SidebarListView) -> SidebarRowView {
        let rowClass = SidebarRowViewPool.rowClass(for: key)
        let (made, kept, retaken) = (templates.made, templates.kept, templates.retaken)
        defer {
            counters.templatesMade += templates.made - made
            counters.templatesKept += templates.kept - kept
            counters.templatesRetaken += templates.retaken - retaken
        }
        // Off screen: past the rows the list would realize (`realizationRect`'s reach), and no row a person touches.
        let reach = (list.enclosingScrollView?.contentView.bounds ?? .null).insetBy(dx: 0, dy: -SidebarStyle.overscan)
        let touched = Set(keptKeys(list))
        return templates.view(for: key, of: rowClass, free: { other in
            if touched.contains(other) { return false }
            guard let row = list.displayed.row(for: other) else { return true }
            return !list.frame(for: row).intersects(reach)
        }, make: {
            let view = rowClass.init(key: key)
            shelf.addSubview(view)
            list.wire(view, key: key)
            return view
        }, retake: { view in
            view.prepareForReuse(key: key)
            list.wire(view, key: key)
        })
    }

    /// A layer outside any window whose change opens the run loop turn's implicit transaction.
    private static let turnMarker = CALayer()

    /// Opens the run loop turn's implicit transaction, so a row's own transaction nests in it: its commit only merges,
    /// and the turn commits once, as for today's row views. Outermost, each row's commit ran AppKit's commit handlers
    /// for the window and encoded it (the shelf is in the list): 22% of the Metal rows' layout in the n5000 drag profile
    /// on cmux19.
    static func joinTurnTransaction() {
        turnMarker.opacity = turnMarker.opacity == 1 ? 0.5 : 1
    }

    /// Lays out and displays `view` and every layer under it, so its layers hold what it shows now. A shown subview that
    /// AppKit has not given a layer yet (it makes them lazily) gets one, so it displays and compiles as the others do;
    /// the walk follows the views too (`SidebarMetalLayerCompiler.children(of:)`), as AppKit adds their layers lazily.
    ///
    /// The layers display through their views (a layer-backed view's `needsDisplay` is its layer's), never through
    /// `NSView.displayIfNeeded`, which first lays out the whole window: a pin's model change then reloaded the list
    /// inside the Metal list's flush, while it drew a row, and the list flushed again for the new layout (n5000 pin,
    /// dark, on cmux19: one flush 265 ms under `sample`; frame p95 old 32.6 ms, Metal 43.1).
    static func settle(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        giveLayers(under: view)
        guard let layer = view.layer else { return }
        var pending = [layer]
        while let next = pending.popLast() {
            next.layoutIfNeeded()
            next.displayIfNeeded()
            pending.append(contentsOf: SidebarMetalLayerCompiler.children(of: next))
        }
    }

    private static func giveLayers(under view: NSView) {
        for subview in view.subviews where !subview.isHidden {
            if subview.layer == nil { subview.wantsLayer = true }
            giveLayers(under: subview)
        }
    }
}

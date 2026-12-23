import AppKit
import CmuxNextWakeups
import QuartzCore

// A live row is drawn by its own view, as the stuck header is, while it moves on its own or a person works its controls:
// Core Animation runs the row's animations in the render server, as for today's rows, and the Metal list draws only the
// row's group line slices. The Metal list compiles a row's model layers, so anything that moves inside a row drew still:
// - a spinner, a pulse, a breath, the braille frames, the agent beam (repeating animations of the status indicator and
//   the agent pill), and a visible spinner kept the Metal frame loop running every display tick (n5000 stream on cmux19:
//   1,258 Metal frames of 1,258 ticks, main thread p50 old 0.29 ms, Metal 0.86);
// - a marquee title, a needs-you glow, a status settle, a hover fill fading (animations that end);
// - the close and more buttons' hover and pressed fills and the lit more button while its menu is open (the pointer
//   works the row's own view, whose layer the Metal list hides).
// The rail's lane is left of the rows' pill edge (`SidebarStyle.groupRailOffset`), so a row's view over the rail drawn
// under it covers none of it.
extension SidebarMetalList {
    /// The live rows within the rows the list would realize: they keep their views (`keptKeys`); one past them gives its
    /// view up as a realized row does, and takes one again when it scrolls near.
    func liveInReach(_ list: SidebarListView) -> [SidebarRowKey] {
        guard !liveRows.isEmpty, let clip = list.enclosingScrollView?.contentView.bounds else { return [] }
        let reach = clip.insetBy(dx: 0, dy: -SidebarStyle.overscan)
        return list.withRowGeometry {
            liveRows.filter { key in
                list.displayed.row(for: key).map { list.frame(for: $0).intersects(reach) } ?? false
            }
        }
    }

    /// Keeps only the live rows the Metal list holds (`held`), at each new snapshot. A row says whether it is live each
    /// time it draws, and a row past the held ones draws nothing, so it would stay live after a fling took it far away:
    /// an n5000 fling over the list gathered every spinning row it passed, and each flush looked through all of them
    /// (`keptKeys`, several times a flush; main thread p95 old 7.2, Metal 31.6 ms, r17 on cmux19). A pruned row that
    /// comes back draws again and turns live again, as it did the first time it came near.
    func pruneLiveRows(_ list: SidebarListView) {
        let layout = list.displayed
        titles.prunedFor = nil // rows moved: the titles shown are looked at again (`pruneShownTitles`)
        if !redrawsFresh.isEmpty {
            redrawsFresh = redrawsFresh.filter { layout.position(of: $0).map(held.rows.contains) ?? false }
        }
        guard !liveRows.isEmpty else { return }
        let kept = liveRows.filter { layout.position(of: $0).map(held.rows.contains) ?? false }
        guard kept.count != liveRows.count else { return }
        for key in liveRows.subtracting(kept) { liveEnds[key] = nil }
        liveRows = kept
        litRows.formIntersection(kept)
        drawnByMetal.formIntersection(kept)
    }

    /// Until when `key`'s row is live: its controls lit (`isLit`), or an animation on its template (`template`, laid out
    /// and displayed, `settle`) or on its own view (a marquee, a hover fill, which the list's configure starts there).
    /// `.infinity` for a repeating one; nil when nothing moves.
    func liveUntil(_ key: SidebarRowKey, template: NSView, in list: SidebarListView, now: CFTimeInterval) -> CFTimeInterval? {
        if isLit(key, in: list) { return .infinity }
        // A first title over the loading bar starts its crossfade once the turn commits (`startTitleArrival`), after
        // this draw: the row is live from now, so its own view takes the arrival as today's view does.
        if let arriving = Self.titleArrival(template, now: now) ?? list.rowViews[key].flatMap({ Self.titleArrival($0, now: now) }) {
            let rest = Self.liveUntil(key, own: list.rowViews[key], template: template, now: now)
            return max(arriving, rest ?? arriving)
        }
        return Self.liveUntil(key, own: list.rowViews[key], template: template, now: now)
    }

    private static func liveUntil(_ key: SidebarRowKey, own view: SidebarRowView?, template: NSView,
                                  now: CFTimeInterval) -> CFTimeInterval? {
        let own = view.flatMap { $0.layer }.flatMap { Self.liveUntil($0, now: now, skipsRowMotion: true) }
        let drawn = template.layer.flatMap { Self.liveUntil($0, now: now) }
        switch (own, drawn) {
        case let (own?, drawn?): return max(own, drawn)
        case let (own?, nil): return own
        case let (nil, drawn?): return drawn
        case (nil, nil): return nil
        }
    }

    /// What the list's row motion animates on a row view's own layer (`RowMotion`, `SidebarDragSpring`): where the row
    /// is, its size, and its fade in or out. The Metal list moves and fades its rows itself, so none of these make a row
    /// live. Counted, a kept row the list moved (a drag, a fold) looked live to `recheckKeptViews` on every turn of the
    /// move, while its draw replayed its look and never said otherwise: n50 drag on cmux19, 2,930 flushes in 352 frames
    /// (r15: 58), CPU p95 old 4.6, Metal 8.3 ms (r17).
    static let rowMotionPaths: Set<String> = ["position", "bounds", "bounds.size", "bounds.origin", "frameOrigin", "frameSize", "opacity"]

    /// When the latest animation under `layer` ends: `.infinity` for a repeating one, nil when none runs past `now`.
    /// `skipsRowMotion`: `layer` is a row view's own, and the list's row motion on it (`rowMotionPaths`) does not count.
    static func liveUntil(_ layer: CALayer, now: CFTimeInterval, skipsRowMotion: Bool = false) -> CFTimeInterval? {
        var latest: CFTimeInterval?
        var pending = [layer]
        while let next = pending.popLast() {
            for key in next.animationKeys() ?? [] {
                guard let animation = next.animation(forKey: key) else { continue }
                if skipsRowMotion, next === layer, let path = (animation as? CAPropertyAnimation)?.keyPath,
                   Self.rowMotionPaths.contains(path) { continue }
                let end = Self.end(of: animation, on: next, now: now)
                if end == .infinity { return .infinity }
                if end > now { latest = max(latest ?? end, end) }
            }
            pending.append(contentsOf: SidebarMetalLayerCompiler.children(of: next))
        }
        return latest
    }

    /// When `animation` on `layer` ends, on the media clock. One not committed yet (begin time 0) starts now; Core
    /// Animation gives a zero duration a quarter second.
    static func end(of animation: CAAnimation, on layer: CALayer, now: CFTimeInterval) -> CFTimeInterval {
        if animation.repeatCount > 1_000 || animation.repeatDuration > 1_000 || !animation.duration.isFinite { return .infinity }
        let begin = animation.beginTime == 0 ? now : layer.convertTime(animation.beginTime, to: nil)
        let once = (animation.duration > 0 ? animation.duration : 0.25) * (animation.autoreverses ? 2 : 1)
        let length = animation.repeatDuration > 0 ? animation.repeatDuration : once * Double(max(1, animation.repeatCount))
        return begin + length
    }

    /// `key`'s row is live or not now (`liveUntil`, at its draw): a row that turns live gets its view at the next flush
    /// (`realizeKept`); one that stops hides its view at once, in the turn the Metal list draws it, so it never shows
    /// twice. A live row whose animations end draws again then (`liveEnds`).
    func noteLive(_ key: SidebarRowKey, until: CFTimeInterval?) {
        if let until, until.isFinite { noteLiveEnd(key, until) } else { liveEnds[key] = nil }
        let live = until != nil
        guard live != liveRows.contains(key) else { return }
        counters.spinnerChanges += 1
        liveChanged = true
        if live {
            liveRows.insert(key)
        } else {
            liveRows.remove(key)
            litRows.remove(key)
            drawnByMetal.remove(key)
            if let list, let view = list.rowViews[key], !keeps(key), !leavesSlot(key, in: list) {
                view.layer?.isHidden = true
            }
        }
        schedule()
    }

    /// A row's controls lit or went out (`SidebarRowView.onControlsLit`, from its own view only: a workspace row's close,
    /// more and pin, a group header's +, more and unpin): the row draws again,
    /// and its view shows while they are lit (`isLit`).
    func noteLit(_ key: SidebarRowKey, _ lit: Bool) { rowsChanged([key]) }

    /// Whether `key`'s own view has a control lit now: asked of the view each time, so a view reused for another row
    /// leaves nothing behind.
    func isLit(_ key: SidebarRowKey, in list: SidebarListView) -> Bool {
        let view = list.rowViews[key]
        let lit = (view as? WorkspaceRowView)?.controlsLit ?? (view as? GroupHeaderRowView)?.controlsLit ?? false
        return lit || drawsHoverWithItsView(key, in: list)
    }

    /// The hovered row is drawn by its own view, as today's list draws it: the list realizes and configures that view
    /// for the hover anyway (`realizeKept`), so its hover look, its fade and its timing are today's by construction,
    /// and no template is laid out to draw the same row again. Drawn from a template, every row a fling carried under a
    /// still pointer laid out and recorded a hovered look once (n5000 over-list fling on cmux19, r19: frame p95 old 8.3,
    /// Metal 16.7 ms; CPU p95 old 6.3 to 7.4, Metal 9.1 to 9.5). Not mid-drag, where no row shows a hover.
    func drawsHoverWithItsView(_ key: SidebarRowKey, in list: SidebarListView) -> Bool {
        list.hoveredKey == key && list.drag == nil && list.rowViews[key] != nil
    }

    /// Until when a live row's own view, which owns its slot (`viewOwns`), keeps moving (a spinner, a marquee, a fade);
    /// nil when it is still. While it moves the row's template rests hidden (its spinner stops), and the title the view shows is the row's.
    /// Laid out again for each change, a spinning row's template kept turning unseen beside its view (verifier-1).
    func ownViewKeepsLive(_ row: SidebarRow, in list: SidebarListView) -> CFTimeInterval? {
        let key = row.key
        guard liveRows.contains(key), !drawnByMetal.contains(key), viewOwns(row, in: list), let own = list.rowViews[key],
              let layer = own.layer, let until = Self.liveUntil(layer, now: CACurrentMediaTime(), skipsRowMotion: true) else { return nil }
        if let template = templates.existing(key), !template.isHidden { template.isHidden = true }
        if let titled = own as? WorkspaceRowView { titles.shown[key] = titled.title.stringValue }
        return until
    }

    /// Whether nothing moves on `key`'s own view now but the list's row motion (a hover fill fading out keeps it live).
    func ownViewIsStill(_ key: SidebarRowKey, in list: SidebarListView) -> Bool {
        guard let layer = list.rowViews[key]?.layer else { return true }
        return Self.liveUntil(layer, now: CACurrentMediaTime(), skipsRowMotion: true) == nil
    }

    /// Arms the one timer for the earliest end of a live row's animations; when it fires those rows draw again, and a row
    /// that no longer moves gives its view up.
    private func noteLiveEnd(_ key: SidebarRowKey, _ until: CFTimeInterval) {
        liveEnds[key] = until
        guard let first = liveEnds.values.min() else { return }
        // A millisecond past the end, so the animation has ended when the row looks again.
        let delay = max(0, first - CACurrentMediaTime()) + 0.001
        liveTimer.schedule(after: .milliseconds(Int((delay * 1_000).rounded(.up)))) { @MainActor [weak self] in
            self?.liveEnded()
        }
    }

    private func liveEnded() {
        let now = CACurrentMediaTime()
        let ended = liveEnds.filter { $0.value <= now }.map(\.key)
        for key in ended { liveEnds[key] = nil }
        if let first = liveEnds.min(by: { $0.value < $1.value }) { noteLiveEnd(first.key, first.value) }
        rowsChanged(ended)
    }

    /// The kept rows' own views (the hover, the selection) start some animations as AppKit lays them out, after this
    /// turn's rows were drawn (a marquee waits for the title's layout): on the next turn, a kept row whose view moves
    /// draws again, and hands itself to its view. It draws from its template, not its kept look (`redrawsFresh`): a look
    /// replayed says nothing of whether the row moves, and the row would be looked at again on every turn.
    /// A kept row that leaves its slot (the row a drag carries, the stuck header, a block, a hidden row) is not looked
    /// at: its own view draws it whatever moves, and the Metal list never draws it, so it never says it is live and was
    /// looked at again on every turn its view moved: n50 drag on cmux19, 4,753 flushes in 436 frames, main thread
    /// p95 one whole frame (8.3 ms, old 4.6); n500 stream 7,020 flushes in 1,237 frames (8.3 ms, old 4.7) (r19).
    func recheckKeptViews(_ list: SidebarListView) {
        let keys = keptKeys(list).filter { !liveRows.contains($0) && list.rowViews[$0] != nil && !leavesSlot($0, in: list) }
        guard !keys.isEmpty else { return }
        DispatchQueue.main.async { [weak self, weak list] in
            guard let self, let list else { return }
            let now = CACurrentMediaTime()
            let moving = keys.filter { key in
                !self.liveRows.contains(key)
                    && list.rowViews[key].flatMap { $0.layer }.flatMap { Self.liveUntil($0, now: now, skipsRowMotion: true) } != nil
            }
            guard !moving.isEmpty else { return }
            self.redrawsFresh.formUnion(moving)
            self.rowsChanged(moving)
        }
    }

    /// Which rows draw where changed in a draw (`drawRow`): the next flush shows and hides the views to match, in this
    /// turn when the rows drew ahead of its commit (`drawAhead`).
    func ownersChanged() {
        liveChanged = true
        schedule()
    }

    /// Whether live `row`'s own view shows it whole now: in the list, not hidden, opaque and at the row's slot. The
    /// view's layer may be hidden: the list shows it for a row its view draws (`hideRowViews`). A view mid-move has its
    /// end frame already (the move runs in the render server). Asked of the view each time.
    func viewOwns(_ row: SidebarRow, in list: SidebarListView) -> Bool {
        guard let view = list.rowViews[row.key], view.superview === list, !view.isHidden, view.layer != nil,
              view.alphaValue > 0.99 else { return false }
        let target = list.frame(for: row), frame = view.frame
        return abs(frame.minX - target.minX) < 0.5 && abs(frame.minY - target.minY) < 0.5
            && abs(frame.width - target.width) < 0.5 && abs(frame.height - target.height) < 0.5
    }

    /// The live rows drawn here (`drawnByMetal`) whose views are ready now: they draw again, left to their views. A view
    /// that stands for its row but was left out of place (not in the list, hidden, faded, at another frame) is put back
    /// at its slot first, as a realized row is (`realizeKept`).
    func handBackToViews(_ list: SidebarListView) {
        guard !drawnByMetal.isEmpty else { return }
        var ready: [SidebarRowKey] = []
        list.withRowGeometry {
            for key in drawnByMetal {
                guard let row = list.displayed.row(for: key) else { continue }
                if !viewOwns(row, in: list), let view = list.rowViews[key] {
                    if view.superview !== list { list.addSubview(view, positioned: .above, relativeTo: list.decorations) }
                    view.isHidden = false
                    RowMotion.place(view, at: list.frame(for: row), opening: nil, hidden: list.suppressed.contains(key), in: list)
                }
                if viewOwns(row, in: list) { ready.append(key) }
            }
        }
        guard !ready.isEmpty else { return }
        view.engine.invalidateRows(ready.map(SidebarMetalRow.id))
    }
}

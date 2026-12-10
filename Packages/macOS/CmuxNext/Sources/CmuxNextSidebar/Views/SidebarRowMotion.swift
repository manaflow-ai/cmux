import AppKit
import CmuxNextDesign

/// The rows one `SidebarListView.apply` animates, all on one spring
/// (cx-bqm6): like a browser's vertical tabs, existing rows move, new rows
/// open their slot and removed rows close theirs, so no row overlaps another
/// or waits for it. Group lines and the chat history blocks move on the same
/// render-server springs from the same begin time (`animate`), so a line ends
/// at its group's last row in every frame (cx-ai79).
@MainActor
struct RowMotion {
    var targets: [(SidebarRowView, NSRect)]
    var appearing: [(SidebarRowView, NSRect)]
    var leaving: [(SidebarRowView, NSRect)]
    var lines: SidebarGroupLineViews.LineMotion
    /// The chat history blocks with their frames (`SidebarChatHistoryViews.place`): they move with the rows.
    var companions: [(NSView, NSRect)] = []
    /// How the rows make room for a new workspace row (`sidebar.insertMotion`); nil for any other change, which
    /// moves on `.move` over the whole distance.
    var insert: SidebarInsertMotion?
    /// How far the rows' edges travel under `insert` (`SidebarInsertMotion.travel`); nil is the whole distance.
    var travel: CGFloat?
    /// The leaving rows a collapse hides (Leo 2026-11-05, ask-71821f1cda: "when you're collapsing a group, the text needs
    /// to fade faster ... you still see like overlapping text sometimes"): they fade out on the short `fadeOut`, not over
    /// the whole `.move` spring, so their text is gone before the slot closes over it and the rows below rise into it.
    var folding: [SidebarRowView] = []

    func run(in list: SidebarListView, from old: SidebarLayout, to layout: SidebarLayout, animated: Bool) {
        let moves = {
            for (view, target) in targets {
                view.animator().frame = target
                view.animator().alphaValue = 1
            }
        }
        // A change without motion also ends a move still running from an earlier one: its springs come off,
        // so every row shows its slot now (`SidebarDragSpring.stop`).
        let views = targets.map(\.0) + appearing.map(\.0) + leaving.map(\.0)
        guard animated else {
            list.settleOpenings()
            Motion.withoutAnimation {
                moves()
                lines.changes()
            }
            SidebarDragSpring.stop(views)
            SidebarRowPassClip.clear(in: list)
            leaving.forEach { Self.closed($0.0, in: list) }
            lines.leaving.forEach { $0.removeFromSuperview() }
            return
        }
        guard Motion.sidebar.animatesMovement(in: list.window) else {
            // Reduce Motion: rows take their places in one step, with no crossfade standing in
            // for the motion (DESIGN P6): no movement, and nothing a person must wait out.
            list.settleOpenings()
            Motion.withoutAnimation {
                moves()
                lines.changes()
                for (view, target) in appearing {
                    view.frame = target
                    view.alphaValue = 1
                    view.clipsToBounds = false
                }
            }
            SidebarDragSpring.stop(views)
            SidebarRowPassClip.clear(in: list)
            // Movement off: the lines and history blocks land too, their earlier springs off (`move`'s snap).
            SidebarDragSpring.move(lines.springs + companions, in: list)
            leaving.forEach { Self.closed($0.0, in: list) }
            lines.leaving.forEach { $0.removeFromSuperview() }
            return
        }
        // Out of a window (or where nothing draws) the springs snap (`SidebarDragSpring.move`): no row opens.
        if list.window == nil || !Motion.canAnimate(in: list) { list.settleOpenings() }
        let passing = passOver(in: list, from: old, to: layout)
        for (view, end) in leaving { view.closingEnd = end }
        let opens = appearing.map(\.0.opens)
        let generations = leaving.map(\.0.reuseGeneration)
        list.rowMoves &+= 1
        let move = list.rowMoves
        let ended = RowMotionEnd { [weak list, appearing, opens, leaving, generations, leavingLines = lines.leaving] in
            leavingLines.forEach { $0.removeFromSuperview() }
            guard let list else { return }
            // A row reopened since keeps clipping until its own open ends.
            for ((view, _), open) in zip(appearing, opens) where view.opens == open {
                view.clipsToBounds = false
                view.clearFoldClip()
            }
            for ((view, _), generation) in zip(leaving, generations) {
                list.finishLeaving(view, generation: generation)
            }
            if list.rowMoves == move {
                Self.land(list)
                SidebarRowPassClip.clear(in: list)
            }
            list.pruneOffscreen()
        }
        let folds = Set(folding.map(ObjectIdentifier.init))
        // The lines fade with their rows, through the rows' own fade (`fade`): one transaction, one begin time, one
        // spring, so a group's header and its rail are at one opacity in every frame.
        Self.animate(frames: targets + appearing + leaving, companions: lines.springs + companions,
                     fades: Self.fades(targets: targets, appearing: appearing, leaving: leaving.filter { !folds.contains(ObjectIdentifier($0.0)) })
                         + lines.fades,
                     in: list, ended: ended,
                     insert: insert, travel: travel)
        Self.fadeOut(folding)
        // The move's springs are on the rows now: in a see-through window each row under a passing row is clipped
        // by them (`SidebarRowPassClip`).
        SidebarRowPassClip(passing: passing, rows: targets.map(\.0)).run(in: list)
    }

    /// `view`'s opacity to `alpha` on `token`'s render-server spring from the opacity on screen: the model value at once
    /// (AppKit keeps `alphaValue` and the layer in step; the zero-length animator group also ends a fade AppKit still
    /// runs on the view), the spring carries what is drawn. With movement off (`Motion.sidebar`: the master switch, the
    /// sidebar category, Reduce Motion) the row is at `alpha` in one frame.
    private static func fade(_ view: NSView, to alpha: CGFloat, _ token: MotionSpring) {
        // Mid-fade the presentation is on screen; otherwise the model value is, as this turn set it (a new row's 0
        // before its first commit, where a recycled layer's presentation still shows its last row's opacity).
        let fading = view.layer?.animation(forKey: "opacity") != nil
        let shown = fading ? view.layer?.presentation()?.opacity ?? Float(view.alphaValue) : Float(view.alphaValue)
        Motion.withoutAnimation { view.animator().alphaValue = alpha }
        guard let layer = view.layer else { return }
        Motion.sidebar.set(layer, "opacity", to: Float(alpha), spring: token, from: shown)
    }

    /// Fades `views` (rows a collapse hides) out on `fadeOut`, from the opacity on screen. Their opacity is 0 at once, so
    /// the move's end recycles them as it does any closed row.
    private static func fadeOut(_ views: [SidebarRowView]) {
        for view in views {
            let shown = view.layer?.presentation()?.opacity ?? Float(view.alphaValue)
            Motion.withoutAnimation { view.alphaValue = 0 }
            if let layer = view.layer { Motion.sidebar.set(layer, "opacity", to: Float(0), fade: .fadeOut, from: shown) }
        }
    }

    /// The views whose opacity this move changes and to what: an opening row and a target still fading in to 1,
    /// a closing row to 0. A handful whatever the list's length (a target already opaque is left out).
    private static func fades(targets: [(SidebarRowView, NSRect)], appearing: [(SidebarRowView, NSRect)],
                              leaving: [(SidebarRowView, NSRect)]) -> [(NSView, CGFloat)] {
        var fades: [(NSView, CGFloat)] = []
        for (view, _) in targets where view.alphaValue != 1 { fades.append((view, 1)) }
        for (view, _) in appearing { fades.append((view, 1)) }
        for (view, _) in leaving { fades.append((view, 0)) }
        return fades
    }

    /// One move of the rows (perf step 4, Leo 2026-10-21: "adding a workspace at the top ... it pushes all the stuff
    /// down"): every frame goes on the render server's `.move` spring from one begin time (`SidebarDragSpring`), so
    /// the rows below an insert move as one with the row opening above them, and no row's frame is written on the
    /// main thread per display frame (AppKit's SwiftUI spring wrote each moving row's frame every frame). The
    /// opacity of the few rows and group lines that open, close or still fade (`fades`) springs on the render server
    /// in the same transaction; AppKit's `.move` group is left as the second leg. `ended` runs once both have ended,
    /// or at once when the display sleeps (`settleAtSleep`).
    /// `companions`: the group lines and chat history blocks, on the same springs in the same transaction, so the
    /// springs' leg (and the display's sleep) waits for them too, even when no row moves (a line growing offscreen).
    /// `insert`: a new workspace row's motion (`SidebarInsertMotion`): its spring for the frames and the fades, and how far
    /// the rows travel (`travel`). Snap first takes off the springs an earlier move left, so nothing slides at all.
    private static func animate(frames: [(SidebarRowView, NSRect)], companions: [(NSView, NSRect)], fades: [(NSView, CGFloat)],
                                in list: SidebarListView, ended: RowMotionEnd, insert: SidebarInsertMotion? = nil,
                                travel: CGFloat? = nil) {
        let token = insert?.token ?? .move
        if travel == 0 { SidebarDragSpring.stop(frames.map { $0.0 as NSView } + companions.map(\.0)) }
        let settle = Self.settle(list)
        // Nothing draws while the display sleeps: the rows, group lines and history blocks show their places now, the
        // springs gone with the move. Both legs carry it, and it runs once: the opacity leg alone ends at once when
        // nothing fades (a reorder of opaque rows), while the springs still run.
        let settleAtSleep: @MainActor () -> Void = { [weak list] in
            guard !ended.isDone else { return }
            SidebarDragSpring.stop(frames.map(\.0))
            for (view, _) in fades { view.layer?.removeAnimation(forKey: "opacity") }
            if let list {
                list.groupLineViews.stopSprings()
                SidebarDragSpring.stop(list.chatHistory.all)
            }
            settle()
            ended.finish()
        }
        let springsEnded = Motion.sidebar.trackMove(token, settleAtSleep: settleAtSleep, completion: { ended.arrive() })
        CATransaction.begin()
        // Runs once every spring added in this transaction has ended or was removed (a reused view, a snap).
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { springsEnded() } } // main-proof: CATransaction.h: the completion block is called on the main thread
        SidebarDragSpring.move(frames.map { ($0.0 as NSView, $0.1) } + companions, in: list, token, travel: travel)
        // The opening, closing and still-fading rows' (and lines') opacity springs on the render server too, in this transaction, so
        // it starts on the frame the slot changes and no main-thread frame drives it (m23 F4: through AppKit's animator
        // the fade began on the next display-link tick, NSAnimationManager writing it per frame, so a new row stayed
        // transparent one refresh after its slot opened and each fade step waited for the main thread).
        for (view, alpha) in fades { Self.fade(view, to: alpha, token) }
        Motion.sidebar.animate(token, in: list, {}, settleAtSleep: settleAtSleep, completion: { ended.arrive() })
        CATransaction.commit()
    }

    /// Puts every row and group line exactly on its layout frame once the last move ended. A move on
    /// the render server's springs (`animate`) set the model frames at once, so this changes nothing
    /// after one; a frame AppKit's SwiftUI spring wrote stops within its rest tolerance, not on the
    /// target: rows stayed half a point off on a 1x screen (aws-m4pro-8), a fraction on Retina.
    /// A drag, a settling drop or a card's flight owns the frames until it ends.
    static func land(_ list: SidebarListView) {
        guard list.drag == nil, list.settling == nil, list.landing == nil else { return }
        Motion.withoutAnimation {
            for (key, view) in list.rowViews where view.closingEnd == nil {
                guard let row = list.displayed.row(for: key) else { continue }
                let target = list.drawnFrame(for: row)
                if view.frame != target { view.frame = target }
            }
            list.groupLineViews.land()
        }
    }

    /// Moves every row by `dy` at once, with the scroll offset (the anchor step of
    /// `SidebarListView.applyKeepingViewport`). A row still closing its slot from an earlier
    /// change moves too, and its close re-targets to its shifted end, so it keeps closing in
    /// place beside its neighbors instead of jumping by `dy` against them (cx-y2uf5).
    static func shift(_ list: SidebarListView, by dy: CGFloat) {
        let closing = list.subviews.compactMap { $0 as? SidebarRowView }.filter { $0.closingEnd != nil && !$0.isHidden }
        Motion.withoutAnimation {
            for view in list.rowViews.values { view.frame.origin.y += dy }
            for view in closing {
                view.frame.origin.y += dy
                view.closingEnd?.origin.y += dy
            }
        }
        // A close on the render server's spring (`animate`) already has its frame at its end, which moved with it:
        // its spring keeps running on top. Only a close whose frame is not at its end re-targets here.
        let retargeted = closing.filter { view in view.closingEnd.map { view.frame != $0 } ?? false }
        guard !retargeted.isEmpty else { return }
        // The close's own completion (`run`) still recycles each row.
        Motion.sidebar.animate(.move, in: list, {
            for view in retargeted {
                guard let end = view.closingEnd else { continue }
                view.animator().alphaValue = 0
                view.animator().frame = end
            }
        })
    }

    /// A row whose close ended (or never animated) goes back to the pool.
    private static func closed(_ view: SidebarRowView, in list: SidebarListView) {
        view.closingEnd = nil
        list.recycle(view)
    }

    /// Places a row that scrolled into view. One still opening (the viewport
    /// held still for an insert above it, then scrolled to it) opens at its slot
    /// as the insert opened it (`SidebarRowOpening`: from zero height on `.move`,
    /// or the new row motion's start and spring) instead of showing whole over
    /// the rows still making room (cx-ai79).
    static func place(_ view: SidebarRowView, at target: NSRect, opening: SidebarRowOpening?, hidden: Bool, in list: SidebarListView) {
        guard let opening, !hidden, Motion.sidebar.animatesMovement(in: list.window) else {
            view.frame = target
            view.alphaValue = hidden ? 0 : 1
            return
        }
        let closed = NSRect(x: target.minX, y: target.minY, width: target.width, height: 0)
        Motion.withoutAnimation {
            view.frame = opening.motion?.openFrame(closed, target: target, nudge: opening.travel ?? 0) ?? closed
            view.alphaValue = 0
            view.clipsToBounds = true
        }
        view.opens += 1
        let open = view.opens
        list.rowMoves &+= 1
        let move = list.rowMoves
        let ended = RowMotionEnd { [view, weak list] in
            if view.opens == open { view.clipsToBounds = false }
            if let list, list.rowMoves == move {
                Self.land(list)
                SidebarRowPassClip.clear(in: list)
            }
        }
        animate(frames: [(view, target)], companions: [], fades: [(view, 1)], in: list, ended: ended,
                insert: opening.motion, travel: opening.travel)
    }

    /// When the display sleeps mid-move (no frame draws, so the move never ends), the rows
    /// take the places the list holds then, without motion: a reload, never the targets this
    /// move captured, which a newer change may have replaced. Rows still leaving go in the
    /// move's completion, which runs right after.
    private static func settle(_ list: SidebarListView) -> @MainActor () -> Void {
        { [weak list] in
            list?.settleOpenings()
            list?.reload(animated: false)
        }
    }

    /// A row this move takes across other rows passes over them (`SidebarRowCrossings`: of two rows that trade places,
    /// the one that travels farther; a workspace whose chat's turn changed going to the top of its list, a re-sort,
    /// the selected row moved): it draws above them, the farthest traveller on top, and it covers them itself: its
    /// background shows its fill over the sidebar's opaque ground until the move has settled, then fades to its own
    /// fill (`passOverCover`, on the render server, gone once it ends), so no title shows through another while every
    /// crossed row stays drawn at full opacity (cx-bqm6, cx-ai79; Leo 2026-11-08: "there's like still a bit of a
    /// flicker on that, like individual top group"). In a see-through window no opaque color matches what is behind
    /// the rows: there nothing is covered and nothing hides. The rows that pass over others are returned, this
    /// move's and the ones still on their way from the move before, and each row under one is clipped to the part
    /// the passing row is not over once the move's springs are on (`SidebarRowPassClip`). Empty on an opaque ground.
    private func passOver(in list: SidebarListView, from old: SidebarLayout, to layout: SidebarLayout) -> [SidebarRowView] {
        // A cover belongs to one move: a later update takes it off every row first. A row gets one again when it
        // passes over others in this move, or when its cover still ran: it is still on its way from the move
        // before (a second change a few frames after the first), and would show the rows under it for the rest.
        var flying: [SidebarRowView] = []
        for view in list.rowViews.values where view.layer?.animation(forKey: Self.coverKey) != nil {
            view.layer?.removeAnimation(forKey: Self.coverKey)
            flying.append(view)
        }
        // A dragged row is hidden under its lifted card, which already draws
        // above the list: no row passes under it, so none hides (cx-ikxz).
        // A row still opening (listed, then placed: New Workspace in New Group) draws nothing yet
        // to pass over with: the rows it crosses stay as they are.
        let rows = targets.compactMap { view, _ -> (view: SidebarRowView, slot: SidebarRowCrossings.Slot)? in
            guard !list.suppressed.contains(view.key), let was = old.row(for: view.key)?.y,
                  let now = layout.row(for: view.key)?.y else { return nil }
            return (view, SidebarRowCrossings.Slot(was: was, now: now))
        }
        let movers = SidebarRowCrossings(rows.map(\.slot)).movers.map { rows[$0] }
        flying.removeAll { view in list.suppressed.contains(view.key) || movers.contains { $0.view === view } }
        // The rows a see-through move before raised that are still on their way: they stay above the rows under them.
        let now = CACurrentMediaTime()
        let passing = list.rowViews.values.filter { view in
            (view.passesOverUntil ?? 0) > now && !list.suppressed.contains(view.key) && !movers.contains { $0.view === view }
        }
        guard !movers.isEmpty || !flying.isEmpty || !passing.isEmpty else { return [] }
        // Only a row that crosses rows is raised: re-adding a view delays its
        // first frames, so a row an insert pushes down would lag the new row
        // opening above it (cx-ai79). The nearest traveller first: the farthest ends on top.
        var top = list.subviews.last(where: { $0 is SidebarRowView })
        for (view, _) in movers where view !== top {
            list.addSubview(view, positioned: .above, relativeTo: top)
            top = view
        }
        if let ground = Self.rowGround(of: list) {
            // A group's block or card lies under its rows (`SidebarGroupLineViews.place`): a row in one moves on
            // the block's paint over the sidebar's.
            let blocks = list.subviews.compactMap { $0 as? GroupLineView }.filter { $0.isBlock && !$0.isHidden }
            for view in movers.map(\.view) + flying {
                // The fill the row shows once it lands (a selection this change made paints now), under the cover.
                view.displayIfNeeded()
                let middle = NSPoint(x: view.frame.midX, y: view.frame.midY)
                let paints = blocks.filter { $0.frame.contains(middle) }.compactMap { $0.layer?.backgroundColor }
                Self.cover(view, over: paints.compactMap(Self.rgb).reduce(ground) { below, paint in paint.composited(over: below) })
            }
            return []
        }
        return passing + movers.map(\.view)
    }

    /// Holds `view`'s background at its fill over `ground`, what the sidebar shows behind it, for one move
    /// (`passOverCover`); `began`: the cover goes on from an earlier one's start.
    private static func cover(_ view: SidebarRowView, over ground: ThemeRGB, began: CFTimeInterval? = nil) {
        guard let layer = view.layer else { return }
        let fill = layer.backgroundColor
        let cover = fill.flatMap(rgb).map { $0.composited(over: ground) } ?? ground
        guard let hold = Motion.sidebar.passOverCover(.move, cover: cover.cgColor, fill: fill, in: view.window) else { return }
        hold.beginTime = began ?? layer.convertTime(CACurrentMediaTime(), from: nil)
        view.passOverGround = ground
        layer.add(hold, forKey: coverKey)
    }

    /// `view`'s fill changed while its cover runs (the row was selected or hovered on its way): the cover goes on
    /// from where it is over the new fill, so the new fill shows at once and the rows under the row stay hidden.
    static func refill(_ view: SidebarRowView) {
        guard let ground = view.passOverGround, let running = view.layer?.animation(forKey: coverKey) else { return }
        cover(view, over: ground, began: running.beginTime)
    }

    private static let coverKey = "cmux.passOverCover"

    private static func rgb(_ color: CGColor) -> ThemeRGB? {
        guard let rgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return nil }
        return ThemeRGB(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, alpha: rgb.alphaComponent)
    }

    /// The opaque color the sidebar shows behind its rows: the theme's sidebar background under what the sidebar's
    /// own views paint over it (`appearance.surfaces.sidebar`, the rail's overlay). Nil in a see-through window
    /// (translucent, frosted, glass, a picture), where the desktop or the picture shows through and no opaque color
    /// matches it, and in a floating sidebar, whose card is overlay glass.
    private static func rowGround(of list: SidebarListView) -> ThemeRGB? {
        list.performWithTheme {
            let scope = list.themeScope, tokens = scope.tokens
            let backdrop = WindowBackdrop(tokens, reduceTransparency: ReduceTransparency.shared.isEnabled,
                                          selection: scope.backdropSelection, tintOpacity: scope.backdropTintOpacity)
            guard backdrop.isOpaque else { return nil }
            var fills: [CGColor] = []
            var ancestor = list.superview
            while let view = ancestor {
                if let fill = view.layer?.backgroundColor, fill.alpha > 0 { fills.append(fill) }
                // A floating card sits on overlay glass (`floatGlass`, a sibling, not an ancestor): its color is not
                // one this walk reads, so the crossed rows hide instead, as in a see-through window.
                if let container = view as? SidebarContainerView {
                    if !container.floatGlass.isHidden { return nil }
                    break
                }
                if view === list.window?.contentView { break }
                ancestor = view.superview
            }
            return fills.reversed().reduce(tokens.sidebarBackground.withAlpha(1)) { ground, fill in
                rgb(fill).map { $0.composited(over: ground) } ?? ground
            }
        }
    }
}

/// A row move's end (`RowMotion.animate`), run once: when both its legs have ended (the render server's
/// frame springs and AppKit's opacity spring), or at once when the display sleeps (`finish`), which
/// either leg's sleep settle runs (the first one; `isDone` skips the other). One per move,
/// with nothing to cancel: a later move makes its own, and the end lands rows only for the newest move.
@MainActor
final class RowMotionEnd {
    private var waiting = 2
    private var body: (@MainActor () -> Void)?

    init(_ body: @escaping @MainActor () -> Void) { self.body = body }

    /// One leg ended; the second runs the end.
    func arrive() {
        waiting -= 1
        if waiting <= 0 { finish() }
    }

    /// The end ran (both legs arrived, or the display slept).
    var isDone: Bool { body == nil }

    /// Runs the end now, once (a later arrival does nothing).
    func finish() {
        let body = self.body
        self.body = nil
        body?()
    }
}

import AppKit
import CmuxNextDesign

/// A layout change that snaps shows in ONE presented frame: a structural change (a split, a close, a zoom, an unzoom:
/// always, `reconcile`), and a keyboard resize press whose frames snap (Reduce Motion, pane animations off).
///
/// CLOSE MOTION 3 (film cm-b-split-reduce, 120 Hz): a change that took its frames in its own turn showed its terminals
/// torn for one refresh: each pane took its new frame in the change's turn, each terminal asked Ghostty for its new size
/// there, and the pass just before that turn's commit found no frame drawn at it (FRAME OWNER S4 keeps the old bounds and
/// frame until then), so the commit showed the new layout with each terminal at its old size beside its ground.
///
/// The Chromium model: the renderer gets the size before the compositor needs its frame. In a shown, live screen the
/// change's own turn gives each resized pane's content its new size ahead (``PaneHostView/drawAhead(sizeChange:)``, as a
/// key press's first refresh is drawn ahead, T-KEYS 3; each ``PaneCommitSurface`` hears it too), and the screen keeps
/// showing what it showed until a frame tick presents the change in one pass: the panes the change took out stay as they
/// were, the panes it brings back stay hidden, the dividers it took out stay, and the rings and dims keep the state they
/// had (`ScreenFrameInput`). So every frame shows one whole layout: the one before the change, then the one after it.
///
/// The tick that shows it is the first one at which every ``PaneCommitSurface`` of a resized pane reported ready and
/// each pane the change brings in has its first picture drawn (a split's new terminal: ``heldSnapAwaitsContent()``),
/// and at the latest the tick ``commitBound`` refreshes after the change. A surface that is not ready then is late: its
/// pane shows its own ground over its content area (``PaneHostView/showsLateGround``), never the surface's old picture
/// at the pane's new size, until the surface reports.
extension ScreenContentView {
    /// The most frame ticks a change waits for its panes' surfaces before it shows: 3 refreshes, 25 ms at 120 Hz. With
    /// the tick itself, a change shows at most 4 refreshes after its turn.
    static let commitBound = 3

    /// Whether a change that snapped shows at the next frame tick: a shown screen in a window whose root runs frames,
    /// with a pane whose host changes size. Gives those hosts their sizes ahead now. `keyPress`: the snap is a keyboard
    /// resize press's (Reduce Motion, pane animations off; RESIZE P0 13, KEY SNAP GRID): each size drawn ahead takes its
    /// grid to the program in the key's turn, as a key spring's first refresh does (RESIZE P0 11), so the program redraws
    /// before the tick shows the press. A structural change's (a split, a close, a zoom) is render only: its grid goes
    /// when it shows.
    func holdsSnapForContent(keyPress: Bool = false) -> Bool {
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return false }
        let strip = stripShift, scale = self.scale
        var resized = false, allResizedHaveSurfaces = true, anyPaneGrew = false
        // The panes a change that still waits asked: one this change no longer resizes takes its ask back (below).
        let asked = frameInput.snapWaitsForContent ? frameInput.commitAwaited : []
        frameInput.commitAwaited = []
        frameInput.snapResizedPanes = []
        frameInput.snapNewPanes = []
        for (pane, frame) in paneFrames {
            guard let host = context.hosts[pane], host.superview === self else { continue }
            guard host.frame.width >= 1, host.frame.height >= 1 else {
                // A pane with no size yet comes in with this change (a split's new pane: its host has no frame until
                // the change shows, and its content draws behind it): the change waits for its content's first picture
                // too (`heldSnapAwaitsContent`). A key press brings no pane in.
                if !keyPress, frame.rect.width >= 1, frame.rect.height >= 1 { frameInput.snapNewPanes.insert(pane) }
                continue
            }
            // As `applyPresentation` places it: on the pixel grid where it shows.
            let placed = frame.rect.offsetBy(dx: (geometry.scrolls(pane: pane) ? strip : 0) - areaOffset(of: pane), dy: -rowOffset(of: pane))
                .pixelEdges(scale)
            guard placed.size != host.frame.size else { continue }
            resized = true
            frameInput.snapResizedPanes.insert(pane)
            let change = CGSize(width: placed.width - host.frame.width, height: placed.height - host.frame.height)
            if change.width > 1 || change.height > 1 { anyPaneGrew = true }
            host.drawAhead(sizeChange: change, keyPress: keyPress)
            // A newer change of the pane replaces the size an older one gave: the older reports are void. A pane with
            // no surface now (its producer went) owes no report: a ground it shows for one goes when this change shows.
            let surfaces = host.content.paneCommitSurfaces()
            guard !surfaces.isEmpty else {
                allResizedHaveSurfaces = false
                frameInput.commitSurfaces[pane] = nil
                continue
            }
            askSurfaces(surfaces, of: pane, change: change)
            frameInput.commitAwaited.insert(pane)
        }
        // A pane the waiting change resized and this one does not (a change taken back in the same wait): its surfaces
        // keep the size they show, and nothing waits for them. One that shows its ground for an older change keeps it
        // until its surfaces report at that size.
        for pane in asked.subtracting(frameInput.commitAwaited) {
            frameInput.commitSurfaces[pane] = nil
            guard let host = context.hosts[pane], host.superview === self else { continue }
            let surfaces = host.content.paneCommitSurfaces()
            if host.showsLateGround, !surfaces.isEmpty {
                askSurfaces(surfaces, of: pane, change: .zero)
            } else {
                for surface in surfaces { surface.commitWillResize(by: .zero) {} }
            }
        }
        guard resized else { return false }
        if ScreenSnapCommit.commitsImmediately(self, keyPress: keyPress, allResizedHaveSurfaces: allResizedHaveSurfaces, anyPaneGrew: anyPaneGrew, newPaneAwaitsFirstPicture: newPaneAwaitsFirstPicture) { return false }
        // The bound is the screen's wait, not one change's: a change that comes while a snap waits keeps the count, so
        // a burst of changes or a held key cannot push the frame out without end. It gets the ticks that are left.
        if !frameInput.snapWaitsForContent { frameInput.snapRefreshesWaited = 0 }
        (frameInput.snapWaitsForContent, frameInput.presentationWaiting) = (true, true)
        context.requestFrames()
        return true
    }

    /// Tells `surfaces` of `pane` that the pane's next commit changes their size by `change`, and notes the reports
    /// they owe: the pane's entry stays until each of them reported (``commitSurfaceIsReady(_:_:of:)``).
    private func askSurfaces(_ surfaces: [any PaneCommitSurface], of pane: PaneID, change: CGSize) {
        frameInput.commitGeneration &+= 1
        let generation = frameInput.commitGeneration
        frameInput.commitSurfaces[pane] = (generation, Array(repeating: false, count: surfaces.count), surfaces.map { ScreenFrameInput.Asked(surface: $0) })
        for (index, surface) in surfaces.enumerated() {
            surface.commitWillResize(by: change) { [weak self] in self?.commitSurfaceIsReady(pane, index, of: generation) }
        }
    }

    /// A surface of `pane` reported that its picture at the change's size shows now. A report of an older change is void.
    /// A pane that showed its ground for it (the change showed at its bound) shows its content again once all of its
    /// surfaces reported.
    private func commitSurfaceIsReady(_ pane: PaneID, _ index: Int, of generation: UInt64) {
        guard var entry = frameInput.commitSurfaces[pane], entry.generation == generation, entry.ready.indices.contains(index) else { return }
        entry.ready[index] = true
        guard entry.ready.allSatisfy({ $0 }) else { return frameInput.commitSurfaces[pane] = entry }
        frameInput.commitSurfaces[pane] = nil
        // A change that still waits shows the pane, with its picture at the new size, when it shows (`presentHeldSnap`).
        if frameInput.snapWaitsForContent, frameInput.commitAwaited.contains(pane) { return }
        context.hosts[pane]?.showsLateGround = false
    }

    /// Whether a held snap waits on at this frame tick. Counts this tick.
    ///
    /// A held snap waits only for the ``PaneCommitSurface``s of its resized panes, and for the first picture of the
    /// panes it brings in, at most ``commitBound`` ticks for all of them together.
    ///
    /// A split's new pane (Aziz, 2026-12-07: "atomic with the pane resizing and introduction of new panes"): its
    /// terminal is made in the split's turn or just after its key's frame, and its renderer draws its first frame on
    /// its own thread. Most splits have that frame at their first tick. One that does not showed the new pane on its
    /// terminal's ground for a frame or two, its strip over nothing (a trace of seven splits, 2026-12-08: one of
    /// them). The snap now waits for that frame as it waits for a resized terminal's, so the pane comes in with its
    /// picture. At the bound it comes in on its ground, as before.
    ///
    /// A terminal reports once its own renderer drew its frame of the new size (the primary screen's reflow, or a
    /// program-drawn screen's last picture at that size), or at its second tick (it then trails its pane, as before):
    /// `TerminalHostView.commitWillResize`. So a split, a close, a zoom or an unzoom shows its terminals at their new
    /// sizes in the frame that shows their panes' new sizes (Aziz, 2026-12-07).
    ///
    /// It never waits for a terminal's program (the user's rule, 2026-11-28: "resizing windows or panes should never be
    /// blocked by waiting for something for any reason"; it supersedes RESIZE P0 20 and 21, where a key press's snap
    /// waited for each full-screen program's redraw at its new grid, up to 4 refreshes). A key press's grid goes to
    /// each resized terminal's program with its size drawn ahead in the key's turn, so the program can redraw by the
    /// tick. One that has not shows its last picture at its pane's new size, clipped or padded, until it redraws, as
    /// in a divider drag: the terminal takes the size with the frame its own renderer drew at it, never later for
    /// the program (`TerminalFramePresenter`).
    func heldSnapAwaitsContent() -> Bool {
        guard frameInput.snapWaitsForContent, window != nil, !isHiddenOrHasHiddenAncestor else { return false }
        frameInput.snapRefreshesWaited += 1
        let waited = frameInput.snapRefreshesWaited
        // A surface that reports only when asked (a terminal's frame, drawn on its renderer's thread) is asked now.
        askAwaitedSurfaces(showsNow: false)
        guard waited <= Self.commitBound else { return false }
        return frameInput.commitAwaited.contains { frameInput.commitSurfaces[$0] != nil } || newPaneAwaitsFirstPicture
    }

    /// Whether a pane the held snap brings in still waits for its content's first picture
    /// (`NSView.paneAwaitsFirstPicture`). O(the panes the snap brings in), each a few casts and one read of its surface.
    private var newPaneAwaitsFirstPicture: Bool {
        frameInput.snapNewPanes.contains { pane in
            guard let host = context.hosts[pane], host.superview === self else { return false }
            return host.content.paneAwaitsFirstPicture
        }
    }

    /// Asks each surface that a waiting change still waits for (``PaneCommitSurface/commitStillAwaited(showsNow:)``).
    /// O(the surfaces of the panes that still wait).
    private func askAwaitedSurfaces(showsNow: Bool) {
        for pane in frameInput.commitAwaited where frameInput.commitSurfaces[pane] != nil {
            guard let host = context.hosts[pane], host.superview === self else { continue }
            let surfaces = host.content.paneCommitSurfaces()
            guard owesReport(pane, named: surfaces) else { continue }
            for surface in surfaces { surface.commitStillAwaited(showsNow: showsNow) }
        }
    }

    /// Whether `pane` is still owed a report by a surface its content names now (`named`). A surface the change asked
    /// that the content no longer names will not draw for this pane, and nothing asks it again: its tab was switched
    /// away from, closed or moved to another pane, or another view covers it. Its report is void here, and with the
    /// last report owed the pane's entry goes. A tab dragged out of its pane into a split of that pane does it in one
    /// turn: the layout asks the leaving tab's terminal, then the pane shows its next tab. The pane then kept its
    /// ground over every tab shown in it, until a later change resized it. O(the surfaces the pane was asked for).
    private func owesReport(_ pane: PaneID, named: [any PaneCommitSurface]) -> Bool {
        guard var entry = frameInput.commitSurfaces[pane] else { return false }
        for (index, asked) in entry.asked.enumerated() where entry.ready.indices.contains(index) && !entry.ready[index] {
            let surface = asked.surface
            if surface == nil || !named.contains(where: { $0 === surface }) { entry.ready[index] = true }
        }
        guard entry.ready.contains(false) else {
            frameInput.commitSurfaces[pane] = nil
            return false
        }
        frameInput.commitSurfaces[pane] = entry
        return true
    }

    /// The frame tick (or a settle: the screen parks, Reduce Motion lands everything) shows the held snap.
    func presentHeldSnap() {
        guard frameInput.snapWaitsForContent else { return }
        // First, while the change still waits: what its new panes' first pass was kept to run changes which content
        // each pane names, and a presentation asked from inside it waits for this one (`ScreenContentView+PlaceWork`).
        runPlaceWork()
        // The change shows now. A surface that reports only when asked reports here and trails its pane with its last
        // picture: nothing asks it after this, so its pane would keep its ground.
        askAwaitedSurfaces(showsNow: true)
        frameInput.snapWaitsForContent = false
        for pane in paneFrames.keys {
            guard let host = context.hosts[pane], host.superview === self else { continue }
            // A surface that did not report by the bound is late: its pane shows its own ground until it does. Each
            // pane this commit places shows its ground only for a report it is still owed: one whose producer went (an
            // older change left it late, and this one found no surface in it, or its content names another now) shows
            // its content again here.
            let surfaces = host.content.paneCommitSurfaces()
            let keepsLastPicture = !surfaces.isEmpty && surfaces.allSatisfy { $0.commitKeepsLastPicture }
            let late = !keepsLastPicture && frameInput.commitSurfaces[pane] != nil && owesReport(pane, named: surfaces)
            if late, !host.showsLateGround { lateSurfaceCommits += 1 }
            host.showsLateGround = late
        }
        frameInput.commitAwaited = []
        applyPresentation()
        ScreenSnapCommit.finishHeld(self)
    }

    /// Each pane host of this screen lets a size drawn ahead go that no placement took (``PaneHostView/snapDidShow()``):
    /// the held snap showed, or a key press was taken back in its own turn. `restingOnly`: only the panes no spring moves
    /// (the key's turn while other panes or the camera still move: no hold begins or ends for a pane at rest, so nothing
    /// else lets its size go; a pane on a spring keeps its size for its hold). A host with no such size does nothing.
    /// O(panes of the screen).
    func releaseUntakenAhead(restingOnly: Bool = false) {
        for (pane, frame) in paneFrames where !restingOnly || frame.rect == frame.targetRect {
            guard let host = context.hosts[pane], host.superview === self else { continue }
            host.snapDidShow()
        }
    }

    /// The pass that shows a layout change begins, before it places the panes: what was kept for the first place of
    /// the panes it brings in runs (``runPlaceWork()``), what the change took out goes
    /// (``hideSnapDeparted()``), the docks' backdrops and the stacking order become the new layout's (`reconcileDock`,
    /// then a canvas's own order), and the rings and dims asked for since the change show (`updateChrome`). They are
    /// part of what a frame shows, so they change with the panes: a dock a zoom takes out keeps its backdrop under its
    /// panes until the frame that shows the zoom, one an unzoom brings back gets its backdrop in the frame that shows
    /// its panes, and the pane that gets the focus at a close keeps its dim while the closed pane shows. The pass is
    /// the change's own turn when nothing waits (it resizes no pane, and the turn does not hold its presentations),
    /// else the presentation the change waited for. A pass with no layout change before it does nothing here.
    func beginShowingChange() {
        runPlaceWork()
        hideSnapDeparted()
        guard frameInput.changeIsUnshown else { return }
        frameInput.changeIsUnshown = false
        // A timed change's panes show in this pass's commit: its first frame.
        showTimedChange()
        reconcileDock()
        reconcileCanvasStacking()
        guard let chrome = frameInput.heldChrome else { return }
        frameInput.heldChrome = nil
        chrome()
    }

    /// The panes and dividers a change took out go. A pane a later change took back stays (it is in the layout again).
    /// The hosts hide here, and a close's hosts are torn down after this turn's commit, so the frame that shows the
    /// change carries no teardown (RESIZE VIDEOS F1: a teardown in a close's first frames missed refreshes).
    func hideSnapDeparted() {
        if !frameInput.snapDepartedDividers.isEmpty {
            for view in frameInput.snapDepartedDividers { view.removeFromSuperview() }
            frameInput.snapDepartedDividers = []
        }
        guard !frameInput.snapDeparted.isEmpty else { return }
        frameInput.snapDeparted = []
        guard zoomDim.hidesDeparted(of: self) else { return }
        context.afterCommit { [weak self] in self?.releaseDeparted() }
    }

    /// Tears down the hosts of the panes a close took out of this screen, once the close showed (`until` nil: every
    /// host the screen kept, a zoom's too: the screen goes).
    func releaseDeparted(until: LayoutViewContext.Retirement? = .landing) {
        context.releaseRetired(of: screenID, until: until)
    }

    /// In the presentation that shows a change, once it placed the panes: the panes the change brought back hidden (a
    /// zoom's covered panes at the unzoom) show, at their places. Returns whether any did.
    func showSnapReturning() -> Bool {
        guard !frameInput.snapReturning.isEmpty else { return false }
        defer { frameInput.snapReturning = [] }
        return context.showReturning(frameInput.snapReturning.filter { paneFrames[$0] != nil }, on: self)
    }
}

/// Helpers for structural snap commit decisions and post-placement finalization (`ScreenContentView+SnapFrame`).
@MainActor
enum ScreenSnapCommit {
    /// Shrinking structural split where every resized surface already reported ready synchronously (e.g. Chromium
    /// chat/browser/New Tab pages that never draw ahead on shrink) and no new pane awaits its first picture: commit
    /// in the key's own turn instead of stalling for an idle display-link refresh.
    static func commitsImmediately(_ screen: ScreenContentView, keyPress: Bool, allResizedHaveSurfaces: Bool, anyPaneGrew: Bool, newPaneAwaitsFirstPicture: Bool) -> Bool {
        let waitsForSurface = screen.frameInput.commitAwaited.contains { screen.frameInput.commitSurfaces[$0] != nil }
        guard !keyPress, !screen.frameInput.snapWaitsForContent, allResizedHaveSurfaces, !anyPaneGrew, !waitsForSurface, !newPaneAwaitsFirstPicture else { return false }
        screen.frameInput.commitAwaited = []
        for pane in screen.frameInput.snapResizedPanes { screen.context.hosts[pane]?.showsLateGround = false }
        return true
    }

    /// Finalizes the held snap the frame tick showed. Untaken draw-ahead sizes go whatever it resizes now: a press taken
    /// back before the tick resizes no pane, so ``finishIfPending(_:)`` has nothing to finish, and the size its first
    /// press drew ahead stayed with Ghostty and the program.
    static func finishHeld(_ screen: ScreenContentView) {
        screen.releaseUntakenAhead()
        finishIfPending(screen)
    }

    /// Finalizes a structural snap once `applyPresentation()` has placed every pane: drops untaken draw-ahead sizes,
    /// notifies resized panes that motion settled (so in-tree Chromium pages flush geometry immediately), and lets
    /// each resized or incoming surface present with the commit (``PaneCommitSurface/commitDidShow()``).
    static func finishIfPending(_ screen: ScreenContentView) {
        guard !screen.frameInput.snapWaitsForContent,
              !screen.frameInput.snapResizedPanes.isEmpty || !screen.frameInput.snapNewPanes.isEmpty else { return }
        let resizedPanes = screen.frameInput.snapResizedPanes, newPanes = screen.frameInput.snapNewPanes
        (screen.frameInput.snapResizedPanes, screen.frameInput.snapNewPanes) = ([], [])
        screen.releaseUntakenAhead()
        for pane in resizedPanes {
            guard let host = screen.context.hosts[pane], host.superview === screen else { continue }
            host.content.notifyPaneMotionSettled()
        }
        for pane in resizedPanes {
            guard let host = screen.context.hosts[pane], host.superview === screen else { continue }
            for surface in host.content.paneCommitSurfaces() { surface.commitDidShow() }
        }
        for pane in newPanes {
            guard let host = screen.context.hosts[pane], host.superview === screen else { continue }
            for surface in host.content.paneIncomingSurfaces() { surface.commitDidShow() }
        }
    }
}

public import AppKit
import CmuxNextPages
import CmuxNextWakeups

/// A page moved into another view (a parked New Tab spare adopted, cx-21zkz): WebKit shows nothing
/// there until the page draws again. The page stays clear until its next frame, or
/// ``revealMovedPage()``.
extension AgentPaneView {
    /// Keeps this view's page clear until its next frame; `drawn` runs then, in the transaction that shows it.
    /// A page whose frame is never reported (a hung web process) shows after `limit` all the same.
    /// `overPicture`: the page's picture stands in under this view until then, so the chat's ground stays out too.
    public func hideMovedPage(limit: Duration = .seconds(3), overPicture: Bool = false, until drawn: @escaping () -> Void) {
        pageContent.alphaValue = 0
        if overPicture { ground.isHidden = true }
        let deadline = DemandTimer(owner: "newTab.moveCover.deadline")
        deadline.schedule(after: limit) { @MainActor [weak self] in
            withExtendedLifetime(deadline) {}
            self?.revealMovedPage()
        }
        redraw.afterNextFrame { [weak self] in
            deadline.cancel()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self?.revealMovedPage()
            drawn()
            CATransaction.commit()
        }
    }

    /// Holds any unpainted Chromium page outside the window over `launchImageView` until painted so see-through text never overlaps the saved picture.
    public func holdChromiumPageUntilPainted(rebuilt: Bool = false) {
        guard pageDrawsOverCovers, !model.hasPainted, !(model.newTab != nil && !rebuilt && model.hasBootPainted) else { return }
        // A page its pane's paint hold has drawing out of sight (``drawUnseenForPaintHold()``) stays there for this picture:
        // the hold's end leaves it where it is (``endDrawingUnseen()``), and it comes back when it painted.
        if drawsUnseenForHold, holdsPageAway, chromiumMove == nil, chromiumMoveWait == nil { drawsUnseenForHold = false } else if holdsPageAway { return }
        holdPageAway(moved: { [weak self] in self?.page?.chromiumWindowMoved() }, bootReveals: model.newTab != nil && !rebuilt)
    }

    /// Shows a page ``hideMovedPage(until:)`` keeps clear.
    public func revealMovedPage() {
        if !ground.standsOverPicture { ground.isHidden = false }
        guard model.hasPainted || (model.newTab != nil && model.hasBootPainted) else { return }
        pageContent.alphaValue = 1
        PageWebView.syncChromiumVisibility(in: pageContent)
    }
}

/// A parked New Tab spare in Chromium moved into a pane (Cmd-N's new workspace, Cmd-T). Chromium draws
/// the page in its own window over the pane: no cover under it and no alpha hides it, and the window
/// follows its view only when told (`moved`). Leo 2026-11-03: "when i make a new workspace (new tab area)
/// it is blank for a split second then the composer comes for a split second and it grows or shrinks to
/// a size for a split second": the window stayed where the spare was parked until another layout moved
/// it, then showed the page laid out at the parked size before Chromium drew it at the pane's.
extension AgentPaneView {
    /// What the next layout in a window does with a Chromium page moved here (``placeMovedChromiumPage(moved:)``).
    struct ChromiumMove {
        /// The page's size where it waited.
        let parkedSize: CGSize
        let requiresFrame: Bool
        /// A page that drew out of sight under a paint hold and keeps that frame (a stand-in's page the daemon's pane
        /// took over): it shows with it when the hold ends before its own frame, not the pane's bare ground.
        let keepsDrawnFrame: Bool
        /// Tells the page's window to follow its view.
        let moved: @MainActor () -> Void
    }

    /// A moved page held outside the window until it drew at `size`, the size its pane rests at.
    @MainActor
    final class ChromiumMoveWait {
        let move: ChromiumMove
        /// The size the page waits for; another one when its pane rests at another size during the hold.
        var size: CGSize
        /// Shows the page after the move cover's limit when it never reports its frame; one per hold.
        let deadline = DemandTimer(owner: "newTab.chromiumMove.deadline")
        /// The page drew at `size` while its pane was still on its spring: it shows in the layout the pane lands in.
        var drewAtRest = false
        /// The page drew at `size` in its landed pane, whether or not it owed its frame then (an answer after it paid
        /// is the new screen; one before, the screen before). Only a wait for another size forgets it.
        var drewAtSize = false
        /// The page keeps what it drew while it owes its frame: the move's own word, or that of a takeover of the same
        /// tab by the daemon's pane that came while this wait ran
        /// (``AgentPaneView/placeMovedChromiumPage(requiringFrame:keepsDrawnFrame:moved:)``).
        var keepsDrawnFrame: Bool
        /// The paint hold the page drew out of sight for ended: a move that keeps its drawn frame no longer waits for
        /// the frame it owes, only for one at its pane's size (``endDrawingUnseen()``).
        var holdEnded = false

        init(move: ChromiumMove, size: CGSize) {
            self.move = move
            self.size = size
            keepsDrawnFrame = move.keepsDrawnFrame
        }
    }

    /// Places this view's Chromium page at its first layout in its new pane. A page already laid out at
    /// the pane's size, in a pane at rest, shows there in that layout's frame; one of another size waits outside
    /// the window, at the size its pane rests at, until it drew a frame there and the pane is at that size, so no
    /// frame at the old size or at a size of the pane's spring shows. `moved` runs
    /// each time the page changes place (by default: its window follows, ``PageWebView/chromiumWindowMoved()``).
    public func placeMovedChromiumPage(requiringFrame: Bool = false, keepsDrawnFrame: Bool = false, moved: (@MainActor () -> Void)? = nil) {
        if requiringFrame, let wait = chromiumMoveWait {
            // The daemon's pane took the tab over while the page waits for its frame: the wait keeps what it drew.
            if keepsDrawnFrame { wait.keepsDrawnFrame = true }
            return
        }
        let follow = moved ?? { [weak self] in self?.page?.chromiumWindowMoved() }
        chromiumMove = ChromiumMove(parkedSize: pageContent.frame.size, requiresFrame: requiringFrame, keepsDrawnFrame: keepsDrawnFrame, moved: follow)
        needsLayout = true
    }

    /// `frame` (where the page draws in this view now) at the size it has once its pane rests. A split's new pane gets
    /// its chat while it is on the split's spring: the chat's first layout there is at a size the pane leaves in the
    /// next frame, and the pane tells the size it will rest at (`RestingPlacement.restContentSizeChange`; the chrome
    /// around the page does not change size in a spring). `frame` itself at rest or outside a pane.
    func restingFrame(of frame: NSRect) -> NSRect {
        guard let change = enclosingRestSizeChange else { return frame }
        return NSRect(x: frame.minX, y: frame.minY, width: max(0, frame.width + change.width), height: max(0, frame.height + change.height))
    }

    /// Where a held page lies while its place in this view is `frame`: outside the window, at the size its pane rests
    /// at. A page that waits for its frame keeps that wait's size to the point, so a spring frame's rounding gives it
    /// no new size.
    func heldPageFrame(of frame: NSRect) -> NSRect {
        var rest = restingFrame(of: frame)
        if let wait = chromiumMoveWait, Self.near(wait.size, rest.size, within: 1) { rest.size = wait.size }
        return Self.awayFrame(of: rest)
    }

    /// Called from ``layout()`` with the page's frame in this view: acts on a pending move once in a window, and on a
    /// held move whose pane landed or now rests at another size (a second split or a close during the hold).
    ///
    /// The held page takes the size its pane will REST at, once, waits for its frame at that size, and shows when the
    /// pane is at that size (SPLIT OPEN, 2026-11-10; Chrome sends a page its final size once and shows it when its
    /// frame at that size came). It waited for a frame at the first layout's size before: in a split that is a size of
    /// the spring (242 pt of 459 in the films of #39993), the page got each later size and never drew one at the first,
    /// and the new pane showed no chat until the wait's bound of 60 frames (75 to 84 frames at 120 Hz, about 650 ms).
    func placeChromiumMove(at frame: NSRect) {
        guard chromiumMove != nil || chromiumMoveWait != nil else { return }
        let rest = restingFrame(of: frame)
        let landed = Self.near(frame.size, rest.size, within: 0.5)
        if let wait = chromiumMoveWait, holdsPageAway {
            if !Self.near(wait.size, rest.size, within: 1) {
                // The pane rests at another size now: the page is laid out there (``layout()``) and the wait follows it.
                // The hold's first deadline stays, so a size that changes in every frame cannot keep the page away.
                askFrame(of: wait, at: rest.size)
            } else if wait.drewAtRest, landed, !owesFrame(wait) {
                showMovedChromiumPage(wait)
            }
            return
        }
        guard let move = chromiumMove, window != nil, frame.width > 0, frame.height > 0, page?.showsChromium == true else { return }
        chromiumMove = nil
        let drawn = !move.requiresFrame && Self.near(rest.size, move.parkedSize, within: 1)
        guard !(drawn && landed) else {
            if holdsPageAway { pageContent.frame = frame; holdsPageAway = false; applyNativeRects() }
            pageContent.layoutSubtreeIfNeeded(); move.moved(); return movedPageShown()
        }
        holdsPageAway = true
        pageContent.frame = Self.awayFrame(of: rest)
        pageContent.layoutSubtreeIfNeeded()
        move.moved()
        // Keep Chromium visible while it renders at the new resting size so `afterFrame` is not throttled.
        page?.setChromiumVisibility(true)
        waitForChromiumMove(move, at: rest.size, drawn: drawn)
    }

    /// A Chromium page moved here waits outside the window for its frame at the size its pane rests at
    /// (``placeChromiumMove(at:)``), or will at its next layout: a pane that showed another tab keeps it until then
    /// (``PanePaintHold``), not its bare ground (Leo 2026-11-22: "the content within neeeds to be ... settling ...
    /// instantly"). False for a page that shows in the layout it lands in (laid out at its pane's size already).
    public var movedPageWaits: Bool {
        guard pageDrawsOverCovers, model.hasPainted else { return false }
        if chromiumMoveWait != nil { return holdsPageAway }
        guard let move = chromiumMove, page?.showsChromium == true, !bounds.isEmpty else { return false }
        let frame = topBar.pageFrame(in: bounds)
        let rest = restingFrame(of: frame)
        return move.requiresFrame || !Self.near(rest.size, move.parkedSize, within: 1) || !Self.near(frame.size, rest.size, within: 0.5)
    }

    /// Runs `body` once the Chromium page moved here shows in place (``placeChromiumMove(at:)``); false when no move
    /// is pending or waits, and the caller waits as for any page.
    public func whenMovedPageShows(_ body: @escaping () -> Void) -> Bool {
        guard chromiumMove != nil || chromiumMoveWait != nil else { return false }
        movedPageWaiters.append(body)
        return true
    }

    /// Runs `body` once the page drew at the size it shows at: a moved Chromium page once it shows in place
    /// (``whenMovedPageShows(_:)``), else after its redraw there (``AgentPageRedraw/when(_:_:)``).
    public func whenDrawnAtItsSize(_ body: @escaping () -> Void) {
        if !whenMovedPageShows(body) { redraw.when(self, body) }
    }

    func movedPageShown() {
        let waiting = movedPageWaiters
        movedPageWaiters = []
        waiting.forEach { $0() }
    }

    private static func near(_ a: CGSize, _ b: CGSize, within limit: CGFloat) -> Bool {
        abs(a.width - b.width) <= limit && abs(a.height - b.height) <= limit
    }

    /// Holds the page until it drew a frame at `size` and its pane is at that size. `drawn`: it is laid out at `size`
    /// already (parked there), so only its pane's landing is waited for. A page that never reports its frame, or a
    /// pane that never lands, shows after the move cover's limit all the same.
    private func waitForChromiumMove(_ move: ChromiumMove, at size: CGSize, drawn: Bool) {
        guard page != nil else { return }
        let wait = ChromiumMoveWait(move: move, size: size)
        chromiumMoveWait = wait
        wait.deadline.schedule(after: .seconds(3)) { @MainActor [weak self, weak wait] in
            guard let self, let wait else { return }
            showMovedChromiumPage(wait)
        }
        if drawn { wait.drewAtRest = true } else { askFrame(of: wait, at: size) }
    }

    /// Asks the page of `wait` for its frame at `size`, the size the wait is for from now. The answer for a size the
    /// wait left is dropped.
    private func askFrame(of wait: ChromiumMoveWait, at size: CGSize) {
        // A size of nothing (a pane not laid out yet, as the daemon's pane's first layout of a tab it took over) is no
        // size the page draws at: the wait keeps what it knows of the size it had, and goes back there next.
        guard size.width >= 2, size.height >= 2 else { return }
        if !Self.near(wait.size, size, within: 1) { wait.drewAtSize = false }
        (wait.size, wait.drewAtRest) = (size, false)
        page?.afterFrame(at: size) { [weak self, weak wait] in
            guard let self, let wait, chromiumMoveWait === wait, wait.size == size else { return }
            // Still on its spring: the page keeps its one size outside the window and shows in the layout the pane
            // lands in (``placeChromiumMove(at:)``), not at a size of the spring.
            let frame = topBar.pageFrame(in: bounds)
            let rest = restingFrame(of: frame)
            // The pane can resize before its next layout retargets this wait. Its old-size answer cannot reveal it.
            guard Self.near(wait.size, rest.size, within: 1) else {
                needsLayout = true
                return
            }
            guard Self.near(frame.size, rest.size, within: 0.5) else {
                wait.drewAtRest = true // it shows when its pane landed and it owes nothing (``placeChromiumMove(at:)``)
                return
            }
            wait.drewAtSize = true
            guard !owesFrame(wait) else { return }
            showMovedChromiumPage(wait)
        }
    }

    /// Whether the page of `wait` still owes the frame its move waits for (``oweNewTabFrame()``). The move's own frame
    /// at its pane's size does not pay it: that frame can be the one the page drew before it took its context, and in
    /// place it showed the screen before for a refresh (the film of 2026-12-08, Cmd-T from a terminal tab: the picture
    /// of "No folder", one refresh of the page with the folder it waited in, then "No folder").
    private func owesFrame(_ wait: ChromiumMoveWait) -> Bool {
        wait.move.requiresFrame && !(wait.keepsDrawnFrame && wait.holdEnded) && owesNewTabFrame
    }

    /// A New Workspace key's page in its create's stand-in pane: the window waits for its owed frame, and at that wait's
    /// end (the hold's limit) the page shows what it drew at its pane's size rather than its pane's bare ground. Its
    /// move, waiting or still to come, keeps its drawn frame as a takeover's does.
    func keepsDrawnFrameWhileOwing() {
        if let wait = chromiumMoveWait { wait.keepsDrawnFrame = true }
        guard let move = chromiumMove else { return }
        chromiumMove = ChromiumMove(parkedSize: move.parkedSize, requiresFrame: move.requiresFrame, keepsDrawnFrame: true, moved: move.moved)
    }

    /// The page drew the frame it owed: a move that kept it out for that frame asks for its frame at its pane's size
    /// once more, and that one shows it. The hold's deadline shows a page that never draws it, as before.
    func owedFrameDrew() {
        guard let wait = chromiumMoveWait, wait.move.requiresFrame, holdsPageAway else { return }
        askFrame(of: wait, at: wait.size)
    }

    /// Brings the page of `wait` back in place; nothing for a wait another one replaced.
    /// Under a paint hold that waits for it, the page stays away: the hold ends, and brings it back in its transaction
    /// (``endDrawingUnseen()``), with the tab it kept going.
    private func showMovedChromiumPage(_ wait: ChromiumMoveWait) {
        guard chromiumMoveWait === wait else { return }
        chromiumMoveWait = nil
        wait.deadline.cancel()
        guard holdsPageAway, !(drawsUnseenForHold && !movedPageWaiters.isEmpty) else { return movedPageShown() }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        pageContent.frame = topBar.pageFrame(in: bounds); holdsPageAway = false; applyNativeRects()
        pageContent.layoutSubtreeIfNeeded(); wait.move.moved(); needsLayout = true; movedPageShown()
        CATransaction.commit()
    }
}

/// A chat or New Tab page in Chromium shown under a pane's paint hold: one that drew before, at another size than it
/// drew at (its tab moved to another pane, or back into the pane it came from), and one that has not drawn at all (a new
/// chat, a New Tab page no spare was ready for). The hold keeps the tab before it on screen until this page drew. In
/// place the page's window is hidden for the hold and draws no frame, so the first frame the hold waits for could not
/// come and the hold lasted its whole limit: the tab before it, with its address row, for 500 ms whatever the page took
/// (Aziz 2026-12-07: "cmd + t from a browser tab shows the previous browser tab's omnibar state for too long"). The page
/// lies outside the window for the hold, at the size its pane rests at, where it draws; the hold's end puts it back in
/// the transaction that shows it.
///
/// A page moved here that waits for its frame at its new pane's size (``movedPageWaits``: a chat that waited drawn
/// while its tab moved to a pane that showed another chat) lies outside the window for that wait already: the hold
/// keeps the tab before it until the wait is over, and brings the page back as it ends.
extension AgentPaneView: PanePaintHoldUnseen {
    public func drawUnseenForPaintHold() -> Bool {
        guard pageDrawsOverCovers, !drawsUnseenForHold else { return false }
        if movedPageWaits {
            drawsUnseenForHold = true
            guard !holdsPageAway else { return true }
            // Away now, before the hold clears its pane: a page in place under a clear pane is hidden to Chromium.
            holdsPageAway = true
            pageContent.frame = heldPageFrame(of: topBar.pageFrame(in: bounds))
            page?.chromiumWindowMoved()
            needsLayout = true
            return true
        }
        guard !holdsPageAway, chromiumMove == nil, chromiumMoveWait == nil else { return false }
        holdsPageAway = true
        drawsUnseenForHold = true
        pageContent.frame = heldPageFrame(of: topBar.pageFrame(in: bounds))
        page?.chromiumWindowMoved()
        needsLayout = true
        return true
    }

    public func endDrawingUnseen() {
        guard drawsUnseenForHold else { return }
        drawsUnseenForHold = false
        // A move's wait that is not over (the hold's limit passed). A page that drew at its pane's size and owes
        // nothing shows now with that frame: its new screen when it paid its debt, or what it drew when it keeps that
        // (a stand-in's page taken over, which no longer waits for the frame it owes). Any other shows when it drew
        // there, as without a hold: shown before, it is its tab row on blank ground (a run of keys, the group's "+").
        if holdsPageAway, let wait = chromiumMoveWait {
            wait.holdEnded = true
            let landed = Self.near(topBar.pageFrame(in: bounds).size, wait.size, within: 1)
            if wait.drewAtSize, landed, !owesFrame(wait) { showMovedChromiumPage(wait) } else { needsLayout = true }
            return
        }
        guard holdsPageAway, chromiumMoveWait == nil else { return }
        pageContent.frame = topBar.pageFrame(in: bounds)
        holdsPageAway = false
        applyNativeRects() // the tab row's holes, taken while it was away, follow it back
        pageContent.layoutSubtreeIfNeeded()
        page?.chromiumWindowMoved()
        needsLayout = true
    }
}

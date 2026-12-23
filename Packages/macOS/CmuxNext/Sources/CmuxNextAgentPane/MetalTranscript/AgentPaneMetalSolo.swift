import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxNextCompat

/// Metal only (``AgentPaneMetalLayout/metalOnly``): React's page keeps the pane's whole frame, so its composer, its asks
/// and its bottom stack stay exactly where and what they are, and the Metal transcript lies over everything of the page
/// above that stack, at the pane's full width. The page stays alive under it (the Metal side reads the frames pushed to
/// it, ``AgentPaneMetalFeed``, and the page asks for its history), with its own transcript hidden
/// (`data-metal-transcript="solo"`, conversation.css), so none of it shows beside the composer's card either. The Metal
/// view is native UI over the page: a Chromium page leaves its rect to it, for drawing and for the mouse
/// (``AgentPaneView/metalNativeRects(in:)``), so every scroll, click, drag and selection there is Metal's.
///
/// The stack's top is the page's report (`pane.toastAvoidance`, the box the toasts keep clear of); before a page reports
/// one, the height its tab's last had (``AgentPaneMetalStackHeights``).
///
/// This is the state each pane's Metal side keeps for it (``AgentPaneMetalSide/solo``).
struct AgentPaneMetalSolo {
    /// `data-metal-transcript` on the page's `<html>`: `solo` hides React's transcript, `split` shows it.
    static let attribute = "metal-transcript"
    /// Space kept above a prompt Previous and Next Turn step to, as the page's thread minimap leaves it.
    static let promptInset = 16.0
    /// How far under the view the chat's end is once Jump to latest shows (VirtualTranscript `JUMP_LATEST_DISTANCE`).
    static let jumpDistance = 80.0

    /// The frame the pane last laid its page out at (``AgentPaneMetalSide/split(_:_:)``).
    var frame: NSRect?
    /// This pane's stack height as its page last reported it.
    var stackHeight: CGFloat?
    /// The page attribute this pane's page was last given.
    var marked: String?
    /// Watches the layout pick from the side's first layout.
    var watcher: OwnedTask?

    /// `frame` above a bottom stack `stack` tall, in a view `flipped` or not.
    static func transcript(in frame: NSRect, stack: CGFloat, flipped: Bool) -> NSRect {
        let height = max(0, frame.height - max(0, stack))
        return NSRect(x: frame.minX, y: flipped ? frame.minY : frame.maxY - height, width: frame.width, height: height)
    }

    /// The prompt top (document points) a step from a view whose top is at `offset` goes to, nil for none.
    static func stepTarget(prompts: [Double], offset: Double, step: AgentTranscriptStep) -> Double? {
        let at = offset + promptInset
        switch step {
        case .previousTurn: return prompts.last { $0 < at - 1 }
        case .nextTurn: return prompts.first { $0 > at + 1 }
        case .previousBookmarkedPrompt, .nextBookmarkedPrompt: return nil
        }
    }
}

extension AgentPaneMetalSide {
    var isSolo: Bool { picks.layout == .metalOnly }

    /// Whether the page hides its transcript under Metal: the reader's place is Metal's then, not the page's
    /// (``AgentPaneMetalPlaceKeeper``).
    var hidesPageTranscript: Bool { solo.marked == "solo" }

    /// The room under the chat's last row: Metal only ends at the composer's top, so the composer's band is not in it
    /// (verify on 5f1bf72: counted twice, the last row stood 90 px too high).
    var footRoom: CGFloat { isSolo ? MacAgentPanePresenter.roomOverComposer : MacAgentPanePresenter.roomOverPageFoot }

    // MARK: The layout pass

    /// The Metal view's frame for a pane laid out at `frame`, or nil to keep the one it has (the same, or no room): side
    /// by side the right half (``AgentPaneMetalResize``), Metal only the page's frame above its bottom stack.
    func metalFrame(_ pane: AgentPaneView, _ frame: NSRect) -> NSRect? {
        watchLayout()
        guard isSolo else { return AgentPaneMetalResize.half(of: frame, current: view.frame) }
        solo.frame = frame
        let rect = AgentPaneMetalSolo.transcript(in: frame, stack: stackHeight(pane, in: frame), flipped: pane.isFlipped)
        guard rect.width >= AgentPaneMetalResize.minimum, rect.height >= AgentPaneMetalResize.minimum, rect != view.frame else { return nil }
        return rect
    }

    /// The page's frame in `frame`: all of it in Metal only, with the Metal view kept over the page, the page's own
    /// transcript hidden and its rect left to Metal; side by side the left half, its transcript shown again.
    func pageFrame(_ pane: AgentPaneView, _ frame: NSRect) -> NSRect {
        let solo = isSolo
        mark(pane, solo: solo)
        if solo { keepAbovePage(pane) }
        cutOverlays(pane)
        pane.applyNativeRects()
        guard !solo else { return frame }
        return NSRect(x: frame.minX, y: frame.minY, width: (frame.width / 2).rounded(.down), height: frame.height)
    }

    /// The pane's switch went off (`debug.metal_transcript` `live`), or its page has a look only it draws (``yields``): React's
    /// transcript shows again, and its rect is the page's.
    func leave(_ pane: AgentPaneView) {
        view.removeFromSuperview()
        cover.removeFromSuperview()
        if !on { rows.ask(pane, on: false) }
        guard hidesPageTranscript else { return }
        mark(pane, solo: false)
        pane.applyNativeRects()
    }

    /// The page stopped sending rows this app cannot read (it is of another build): the pane shows React's transcript, which needs
    /// none, and not the last rows that did read.
    func giveUp() {
        guard on, let pane else { return }
        on = false
        step("the page gave up")
        pane.needsLayout = true
    }

    /// How tall the page's bottom stack is for a page at `frame`, from its last report; while the page is held away (its
    /// report is of where it was) or has not reported, what it last was.
    private func stackHeight(_ pane: AgentPaneView, in frame: NSRect) -> CGFloat {
        let kept = AgentPaneMetalStackHeights()
        if !pane.holdsPageAway, let box = pane.model.toastAvoidance, box.rect.height > 0 {
            let rect = AgentPaneView.sessionInfoOverlayRect(box.rect, page: frame, zoom: pane.pageBoxZoom(box.zoom), flipped: pane.isFlipped)
            let height = pane.isFlipped ? frame.maxY - rect.minY : rect.maxY - frame.minY
            if solo.stackHeight != height { kept.remember(height, tab: pane.model.tabKey()) }
            solo.stackHeight = height
            return height
        }
        return solo.stackHeight ?? kept.height(tab: pane.model.tabKey())
    }

    /// Tells the page whether its transcript shows: a page-host page keeps it on every later document.
    private func mark(_ pane: AgentPaneView, solo hides: Bool) {
        let value = hides ? "solo" : "split", attribute = AgentPaneMetalSolo.attribute
        guard solo.marked != value else { return }
        solo.marked = value
        if let page = pane.page {
            page.setDocumentAttribute(attribute, value)
        } else {
            pane.evaluateScript("document.documentElement?.setAttribute('data-\(attribute)', '\(value)');")
        }
    }

    /// A page view put back in its pane (a parked page's return) goes on top: the Metal view and its cover go back over it.
    private func keepAbovePage(_ pane: AgentPaneView) {
        let views = pane.subviews
        guard let page = views.firstIndex(of: pane.pageContent), let metal = views.firstIndex(of: view), metal < page else { return }
        pane.addSubview(view, positioned: .above, relativeTo: pane.pageContent)
        if cover.superview === pane { pane.addSubview(cover, positioned: .above, relativeTo: view) }
    }

    // MARK: Between layout passes

    /// The page's bottom stack moved (a draft grew a line, a question came): the pane lays out again before its next
    /// frame, and the Metal view's foot follows the stack's top there (with the reader's place kept, as at any size).
    /// So it does when the page's zoom changed, whose boxes are all placed again then.
    func stackMoved(_ pane: AgentPaneView) {
        guard on, view.superview === pane else { return }
        let zoomed = view.zoom != pane.pageBoxZoom(nil)
        guard zoomed || isSolo && solo.frame.flatMap({ metalFrame(pane, $0) }) != nil else { return }
        pane.needsLayout = true
    }

    /// Leaves what the page draws over the transcript to it: its menus and pickers, the find bar, the picture viewer
    /// (`pane.sessionInfo.overlays`, webviews metalRows/overTranscript.ts). Verify on 768eb1fe: the find bar was all under
    /// Metal, and the slash menu's and the model picker's first 9 px.
    func cutOverlays(_ pane: AgentPaneView) {
        guard on, isSolo, view.superview === pane else {
            view.openings = []
            return
        }
        guard !pane.holdsPageAway else { return }
        let page = pane.page?.frame ?? pane.webView.frame
        view.openings = pane.model.sessionInfo.overlays.compactMap { overlay in
            let zoom = pane.pageBoxZoom(overlay.zoom)
            let box = AgentPaneView.sessionInfoOverlayRect(overlay.rect, page: page, zoom: zoom, flipped: pane.isFlipped)
            let rect = view.convert(box, from: pane)
            return rect.intersects(view.bounds) ? .init(rect: rect, radius: overlay.radius * zoom) : nil
        }
    }

    /// The live panes and their Metal and page frames, in pane points (`debug.metal_transcript` `state`).
    static var frames: [(metal: NSRect, page: NSRect)] {
        panes.compactMap { pane in
            side(of: pane, create: false).flatMap { $0.on ? ($0.view.frame, pane.pageContent.frame) : nil }
        }
    }

    // MARK: The pick

    /// Follows the pick from the side's first layout: a change, from Debug Settings or the action, moves its pane.
    private func watchLayout() {
        guard solo.watcher == nil else { return }
        let picks = picks, first = picks.layout
        // task-owner: this side's watcher of the Metal transcript layout pick, for the side's lifetime (DEBUG)
        solo.watcher = Task { [weak self] in
            var last = first
            for await layout in ObservationStream({ picks.layout }) where layout != last {
                last = layout
                self?.layoutPicked()
            }
        }.owned()
    }

    /// The pane lays out again in the layout picked. Metal only covers at once (its frame grows over React's page in the
    /// next pass, which then hides its transcript); side by side shows React's transcript first and moves once the page
    /// drew it, so the half React gets back never draws empty.
    private func layoutPicked() {
        guard on, let pane else { return }
        if isSolo {
            pane.needsLayout = true
        } else {
            mark(pane, solo: false)
            pane.redraw.afterNextFrame { [weak pane] in pane?.needsLayout = true }
        }
    }

    /// The reader sent a prompt: they go to the chat's end and follow it, their place let go.
    func followEnd() {
        if place != nil, !awaitingReset { decide(at: nil, how: "end") }
        view.surface.viewport.followEnd()
        view.setNeedsRedraw()
    }

    /// Jump to latest: they ride to the chat's end and follow it.
    func rideToEnd() {
        if place != nil, !awaitingReset { decide(at: nil, how: "end") }
        view.rideToEnd()
    }

    // MARK: Previous and Next Turn

    /// Previous and Next Turn (Ctrl-Opt-Up and Down, wherever the pane's keyboard is, its composer too) in Metal only:
    /// the Metal transcript steps to the prompt above or below the one at its top. False when the page should take it
    /// (side by side, or the bookmarked prompts, which only the page knows).
    func stepPrompt(_ step: AgentTranscriptStep) -> Bool {
        guard on, isSolo, !yields else { return false }
        let surface = view.surface, document = surface.document
        let prompts = document.items.indices.filter { document.items[$0].role == .user }
            .map { document.top(of: document.firstBlock(ofItem: $0)) }
        guard let target = AgentPaneMetalSolo.stepTarget(prompts: prompts, offset: surface.viewport.offset, step: step) else {
            return step == .previousTurn || step == .nextTurn
        }
        surface.setOffset(max(0, target - AgentPaneMetalSolo.promptInset), byReader: true)
        view.setNeedsRedraw()
        return true
    }
}
#endif

extension AgentPaneView {
    /// The Metal transcript's rect over the page in `page`'s coordinates, in Metal only (DEBUG): a Chromium page leaves it
    /// uncovered, and the mouse there goes to it (``applyNativeRects()``).
    func metalNativeRects(in page: NSView) -> [CGRect] {
        // A page held out of the window leaves the rect Metal has over it once it is back: left for then, the page's window
        // came back whole and showed its empty view over the transcript for a frame (verify on 26550e7).
        let home = holdsPageAway ? topBar.pageFrame(in: bounds) : page.frame
        let away = CGVector(dx: page.frame.minX - home.minX, dy: page.frame.minY - home.minY)
        return metalPlaces.map { page.convert($0.offsetBy(dx: away.dx, dy: away.dy), from: self) }
    }

    /// Where the Metal transcript lies over the page, in this view: its rect less what the page draws over it (DEBUG, Metal
    /// only).
    var metalPlaces: [CGRect] {
        guard let metal = metalOverPage else { return [] }
        #if DEBUG || CMUX_BENCH_HOOKS
        let openings = AgentPaneMetalSide.side(of: self, create: false)?.view.openings ?? []
        let shown = openings.reduce([metal.bounds]) { pieces, opening in
            pieces.flatMap { AgentPaneSessionInfoPanel.subtract(opening.rect, from: $0) }
        }
        return shown.map { convert($0, from: metal) }
        #else
        return [convert(metal.bounds, from: metal)]
        #endif
    }

    /// The Metal transcript while it lies over the page (DEBUG, Metal only). A cover over the page goes under it: the page
    /// it stands for has no transcript in it.
    var metalOverPage: NSView? {
        #if DEBUG || CMUX_BENCH_HOOKS
        guard let side = AgentPaneMetalSide.side(of: self, create: false), side.on, side.isSolo,
              side.view.superview === self, !side.view.isHidden else { return nil }
        return side.view
        #else
        return nil
        #endif
    }

    /// The page's popups moved: the Metal transcript over the page leaves them their places (DEBUG, Metal only).
    func cutMetalOverlays() {
        #if DEBUG || CMUX_BENCH_HOOKS
        AgentPaneMetalSide.side(of: self, create: false)?.cutOverlays(self)
        #endif
    }

    /// The page's bottom stack moved: the Metal transcript over the page follows its top edge (DEBUG, Metal only).
    func metalStackMoved() {
        #if DEBUG || CMUX_BENCH_HOOKS
        AgentPaneMetalSide.side(of: self, create: false)?.stackMoved(self)
        #endif
    }

    /// Previous and Next Turn step the Metal transcript in Metal only (DEBUG); false: the page steps.
    func metalStep(_ step: AgentTranscriptStep) -> Bool {
        #if DEBUG || CMUX_BENCH_HOOKS
        AgentPaneMetalSide.side(of: self, create: false)?.stepPrompt(step) == true
        #else
        false
        #endif
    }
}

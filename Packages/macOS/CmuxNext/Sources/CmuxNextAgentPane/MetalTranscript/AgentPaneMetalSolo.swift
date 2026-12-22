import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxNextCompat
import ObjectiveC

/// Metal only (``AgentPaneMetalLayout/metalOnly``): React's page keeps the pane's whole frame, so its composer, its asks
/// and its bottom stack stay exactly where and what they are, and the Metal transcript lies over everything of the page
/// above that stack, at the pane's full width. The page stays alive under it (the Metal side reads the frames pushed to
/// it, ``AgentPaneMetalFeed``, and the page asks for its history), with its own transcript hidden
/// (`data-metal-transcript="solo"`, conversation.css), so none of it shows beside the composer's card either. The Metal
/// view is native UI over the page: a Chromium page leaves its rect to it, for drawing and for the mouse
/// (``AgentPaneView/metalNativeRects(in:)``), so every scroll, click, drag and selection there is Metal's.
///
/// The stack's top is the page's report (`pane.toastAvoidance`, the box the toasts keep clear of); before a page reports
/// one, the last height any page reported this launch, else ``stackGuess``.
@MainActor
final class AgentPaneMetalSolo {
    private static var key: UInt8 = 0
    /// `data-metal-transcript` on the page's `<html>`: `solo` hides React's transcript, `split` shows it.
    static let attribute = "metal-transcript"
    /// The bottom stack's height, points, before any page reported one: a composer card and its quiet row.
    static let stackGuess: CGFloat = 108
    /// The newest stack height a page reported, any pane: a pane whose page has not reported yet starts from it.
    private static var lastStack: CGFloat?
    /// Space kept above a prompt Previous and Next Turn step to, as the page's thread minimap leaves it.
    static let promptInset = 16.0

    /// The frame the pane last laid its page out at (``AgentPaneMetalSide/split(_:_:)``).
    private var frame: NSRect?
    /// This pane's stack height as its page last reported it.
    private var stackHeight: CGFloat?
    /// The page attribute this pane's page was last given.
    private var marked: String?

    private init() {}

    private static func state(of pane: AgentPaneView) -> AgentPaneMetalSolo {
        if let state = objc_getAssociatedObject(pane, &key) as? AgentPaneMetalSolo { return state }
        let state = AgentPaneMetalSolo()
        objc_setAssociatedObject(pane, &key, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }

    static var isOn: Bool { AgentPaneMetalLayout.current == .metalOnly }

    /// Whether `pane`'s page hides its transcript under Metal: the reader's place is Metal's then, not the page's
    /// (``AgentPaneMetalPlaceKeeper``).
    static func hidesTranscript(of pane: AgentPaneView) -> Bool { state(of: pane).marked == "solo" }

    /// The room under the chat's last row: Metal only ends at the composer's top, so the composer's band is not in it
    /// (verify on 5f1bf72: counted twice, the last row stood 90 px too high).
    static var footRoom: CGFloat { isOn ? MacAgentPanePresenter.roomOverComposer : MacAgentPanePresenter.roomOverPageFoot }

    // MARK: The layout pass

    /// The Metal view's frame for a pane laid out at `frame`, or nil to keep `current` (the same frame, or no room): side
    /// by side the right half (``AgentPaneMetalResize``), Metal only the page's frame above its bottom stack.
    static func metalFrame(_ pane: AgentPaneView, _ frame: NSRect, current: NSRect) -> NSRect? {
        watchLayout()
        guard isOn else { return AgentPaneMetalResize.half(of: frame, current: current) }
        state(of: pane).frame = frame
        let rect = transcript(in: frame, stackTop: stackTop(pane, in: frame), flipped: pane.isFlipped)
        guard rect.width >= AgentPaneMetalResize.minimum, rect.height >= AgentPaneMetalResize.minimum, rect != current else { return nil }
        return rect
    }

    /// The page's frame in `frame`: all of it in Metal only, with the Metal view kept over the page, the page's own
    /// transcript hidden and its rect left to Metal; side by side the left half, its transcript shown again.
    static func pageFrame(_ pane: AgentPaneView, _ frame: NSRect, side: AgentPaneMetalSide) -> NSRect {
        let solo = isOn
        mark(pane, solo: solo)
        if solo { keepAbovePage(pane, side.view) }
        pane.applyNativeRects()
        guard !solo else { return frame }
        return NSRect(x: frame.minX, y: frame.minY, width: (frame.width / 2).rounded(.down), height: frame.height)
    }

    /// The pane's switch went off (`debug.metal_transcript` `live`): React's transcript shows again, and its rect is the
    /// page's.
    static func left(_ pane: AgentPaneView) {
        guard state(of: pane).marked == "solo" else { return }
        mark(pane, solo: false)
        pane.applyNativeRects()
    }

    /// `frame` above the stack whose top edge is at `stackTop` (nil: not reported, the remembered height or the guess),
    /// in a view `flipped` or not.
    static func transcript(in frame: NSRect, stackTop: CGFloat?, flipped: Bool) -> NSRect {
        let height = lastStack ?? stackGuess
        let top = min(max(stackTop ?? (flipped ? frame.maxY - height : frame.minY + height), frame.minY), frame.maxY)
        return flipped ? NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: top - frame.minY)
            : NSRect(x: frame.minX, y: top, width: frame.width, height: frame.maxY - top)
    }

    /// The page's bottom stack's top edge in the pane for a page at `frame`, from its last report; while the page is held
    /// away (its report is of where it was) or has not reported, from the height it last had.
    private static func stackTop(_ pane: AgentPaneView, in frame: NSRect) -> CGFloat? {
        let state = state(of: pane)
        if !pane.holdsPageAway, let box = pane.model.toastAvoidance, box.rect.height > 0 {
            let rect = AgentPaneView.sessionInfoOverlayRect(box.rect, page: frame, zoom: pane.pageBoxZoom(box.zoom), flipped: pane.isFlipped)
            let height = pane.isFlipped ? frame.maxY - rect.minY : rect.maxY - frame.minY
            state.stackHeight = height
            lastStack = height
            return pane.isFlipped ? rect.minY : rect.maxY
        }
        guard let height = state.stackHeight else { return nil }
        return pane.isFlipped ? frame.maxY - height : frame.minY + height
    }

    /// Tells the page whether its transcript shows: a page-host page keeps it on every later document.
    private static func mark(_ pane: AgentPaneView, solo: Bool) {
        let value = solo ? "solo" : "split"
        let state = state(of: pane)
        guard state.marked != value else { return }
        state.marked = value
        if let page = pane.page {
            page.setDocumentAttribute(attribute, value)
        } else {
            pane.evaluateScript("document.documentElement?.setAttribute('data-\(attribute)', '\(value)');")
        }
    }

    /// A page view put back in its pane (a parked page's return) goes on top: the Metal view and its cover go back over it.
    private static func keepAbovePage(_ pane: AgentPaneView, _ view: MetalTranscriptNSView) {
        let views = pane.subviews
        guard let page = views.firstIndex(of: pane.pageContent), let metal = views.firstIndex(of: view), metal < page else { return }
        pane.addSubview(view, positioned: .above, relativeTo: pane.pageContent)
        if let cover = cover(of: pane) { pane.addSubview(cover, positioned: .above, relativeTo: view) }
    }

    private static func cover(of pane: AgentPaneView) -> NSView? { pane.subviews.first { $0 is AgentPaneMetalCover } }

    // MARK: Between layout passes

    /// The page's bottom stack moved (a draft grew a line, a question came): the pane lays out again before its next
    /// frame, and the Metal view's foot follows the stack's top there (with the reader's place kept, as at any size).
    static func stackMoved(_ pane: AgentPaneView) {
        guard isOn, let side = AgentPaneMetalSide.side(of: pane, create: false), side.on, side.view.superview === pane,
              let frame = state(of: pane).frame, metalFrame(pane, frame, current: side.view.frame) != nil else { return }
        pane.needsLayout = true
    }

    /// The live panes and their Metal and page frames, in pane points (`debug.metal_transcript` `state`).
    static var frames: [(metal: NSRect, page: NSRect)] {
        AgentPaneMetalSide.panes.compactMap { pane in
            AgentPaneMetalSide.side(of: pane, create: false).flatMap { $0.on ? ($0.view.frame, pane.pageContent.frame) : nil }
        }
    }
}

extension AgentPaneMetalSolo {
    /// Watches the pick, from the first layout with a Metal side: a change from Debug Settings or the action moves every
    /// live pane (``apply()``).
    private static var watcher: OwnedTask?

    private static func watchLayout() {
        guard watcher == nil else { return }
        let first = AgentPaneMetalLayout.current
        // task-owner: the app's one watcher of the Metal transcript layout pick, for the app's lifetime (DEBUG)
        watcher = Task { @MainActor in
            var last = first
            for await layout in ObservationStream({ AgentPaneMetalLayout.current }) where layout != last {
                last = layout
                apply()
            }
        }.owned()
    }

    /// The layout changed: every live side lays out again in it. Metal only covers at once (its frame grows over React's
    /// page in the next pass, which then hides its transcript); side by side shows React's transcript first and moves
    /// once the page drew it, so the half React gets back never draws empty.
    static func apply() {
        let solo = isOn
        for pane in AgentPaneMetalSide.panes where AgentPaneMetalSide.side(of: pane, create: false)?.on == true {
            if solo {
                pane.needsLayout = true
                continue
            }
            mark(pane, solo: false)
            pane.redraw.afterNextFrame { [weak pane] in pane?.needsLayout = true }
        }
    }

    /// Previous and Next Turn (Ctrl-Opt-Up and Down, wherever the pane's keyboard is, its composer too) in Metal only:
    /// the Metal transcript steps to the prompt above or below the one at its top. False when the page should take it
    /// (side by side, or the bookmarked prompts, which only the page knows).
    static func step(_ pane: AgentPaneView, _ step: AgentTranscriptStep) -> Bool {
        guard isOn, let side = AgentPaneMetalSide.side(of: pane, create: false), side.on else { return false }
        let surface = side.view.surface, document = surface.document
        let prompts = document.items.indices.filter { document.items[$0].role == .user }
            .map { document.top(of: document.firstBlock(ofItem: $0)) }
        guard let target = stepTarget(prompts: prompts, offset: surface.viewport.offset, step: step) else {
            return step == .previousTurn || step == .nextTurn
        }
        surface.setOffset(max(0, target - promptInset), byReader: true)
        side.view.setNeedsRedraw()
        return true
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
#endif

extension AgentPaneView {
    /// The Metal transcript's rect over the page in `page`'s coordinates, in Metal only (DEBUG): a Chromium page leaves it
    /// uncovered, and the mouse there goes to it (``applyNativeRects()``).
    func metalNativeRects(in page: NSView) -> [CGRect] {
        #if DEBUG || CMUX_BENCH_HOOKS
        guard AgentPaneMetalSolo.isOn, let side = AgentPaneMetalSide.side(of: self, create: false), side.on,
              side.view.superview === self, !side.view.isHidden else { return [] }
        return [page.convert(side.view.frame, from: self)]
        #else
        return []
        #endif
    }

    /// The page's bottom stack moved: the Metal transcript over the page follows its top edge (DEBUG, Metal only).
    func metalStackMoved() {
        #if DEBUG || CMUX_BENCH_HOOKS
        AgentPaneMetalSolo.stackMoved(self)
        #endif
    }

    /// Previous and Next Turn step the Metal transcript in Metal only (DEBUG); false: the page steps.
    func metalStep(_ step: AgentTranscriptStep) -> Bool {
        #if DEBUG || CMUX_BENCH_HOOKS
        AgentPaneMetalSolo.step(self, step)
        #else
        false
        #endif
    }
}

import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// The parent view of a pane's Chromium window. The fork's
/// `CmuxParentViewTracker` keeps the page window over this view, clips it to
/// the visible rect, and punches holes where `cmuxOcclusionRects` says native
/// UI must show above the page (find bar, prompt bar) or must get the mouse
/// (the window's dividers and switcher, `BrowserWindowOcclusionProviding`),
/// and masks it to `cmuxClipPath` (rounded pane and window corners).
final class CEFHostView: NSView {
    /// Rects in this view's coordinates where native UI covers the page.
    var occlusionRects: [CGRect] = [] {
        didSet {
            guard occlusionRects != oldValue else { return }
            if frameAtUpdate != nil { occlusionPostPending = true } else { postGeometryChange() }
        }
    }
    /// The frame when a layout began that sets this view's occlusion and then its frame (``beginFrameUpdate()``).
    var frameAtUpdate: CGRect?
    var occlusionPostPending = false
    /// Rounded native UI over the page (the prompt and find bars), in this
    /// view's coordinates. They leave the clip path (`cmuxClipPath`) with their
    /// corners, so the page shows around a rounded bar's corners instead of a
    /// square hole of pane ground, and the mouse inside them goes to the bar.
    var roundedOcclusions: [CEFClipShape.RoundedRect] = [] {
        didSet {
            guard roundedOcclusions != oldValue else { return }
            if frameAtUpdate != nil { occlusionPostPending = true } else { postGeometryChange() }
        }
    }
    private var windowObserver: (any NSObjectProtocol)?
    private weak var cardClipArea: PaneContentAreaView?
    /// The shown page's own background (`CEFTab.pageBackdropColor`). While
    /// the window live-resizes, this view fills with it instead of the pane
    /// ground: the page window's gap shows this view until Chromium's frame
    /// at the new size arrives (`CEFTab+ResizeBackdrop`).
    var pageBackdrop: CGColor? {
        didSet { if pageBackdrop != oldValue { updateBackground() } }
    }
    /// The shown page is see-through (a cmux page, `CEFTab.pageSeeThrough`): this view under it
    /// paints nothing, so the pane and the window backdrop show as under a WebKit page.
    var pageSeeThrough = false {
        didSet { if pageSeeThrough != oldValue { updateBackground() } }
    }

    /// Called when the window starts a live resize (`CEFPaneHost` re-reads
    /// the shown page's background).
    var liveResizeWillStart: (() -> Void)?
    /// Hands files dragged in from another app to the shown page (`CEFFileDragRelay`).
    let fileDrag = CEFFileDragRelay()
    /// Layer hosting (fork API 26) of the page window over this view (`CEFLayerHosting`).
    let layerHosting = CEFLayerHosting()
    /// In-tree hosting (fork API 39) of the page over this view: its own view in this view, no page window.
    let inTree = CEFInTreeHosting()
    /// At most one geometry post a display frame while the page is detached for a drag (``postGeometryChange()``).
    private(set) lazy var postCoalescer = CEFGeometryPostCoalescer(view: self)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        updateBackground()
        fileDrag.view = self
        layerHosting.view = self
        inTree.view = self
        // An owed post goes before the page window attaches again: the landing places it at the final geometry.
        layerHosting.willAttach = { [weak self] in self?.postCoalescer.flush() }
        #if DEBUG || CMUX_BENCH_HOOKS
        Self.registerMotionSampler()
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Presses on the page area

    /// A press reaches this view only where the page window takes no mouse: the whole page before a
    /// tab's first real page (the New Tab page, a blank page), which is cut out of the page window
    /// (`CEFTab.applyOcclusion`). Chromium focuses the web contents on such a press, and the omnibox
    /// blurs (`OmniboxViewViews::OnBlur`), so the press makes this view first responder: an edit in
    /// the omnibar ends there (its typed text stays), and the focus model reads the responder as the
    /// pane's page (`FocusResponderClassifier`) and gives the page the keyboard, as a press inside
    /// the page window does (Lawrence 2026-10-30: "i click outside and omnibar is still focused").
    override var acceptsFirstResponder: Bool { true }
    /// Not a stop of the keyboard loop: only a press focuses the page this way.
    override var canBecomeKeyView: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { focusPageOnPress() }
    override func rightMouseDown(with event: NSEvent) {
        focusPageOnPress()
        super.rightMouseDown(with: event)
    }
    override func otherMouseDown(with event: NSEvent) { focusPageOnPress() }

    private func focusPageOnPress() {
        guard let window, window.firstResponder !== self else { return }
        window.makeFirstResponder(self)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateBackground() }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); if superview != nil { updateBackground() } }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        liveResizeWillStart?()
        // Only a resize a person drags (a mouse button down) detaches the page; a display change also starts one.
        layerHosting.windowLiveResize(active: true, byPerson: NSEvent.pressedMouseButtons != 0)
        updateBackground()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        layerHosting.windowLiveResize(active: false)
        updateBackground()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let wasEmpty = bounds.isEmpty
        // Before super, whose frame notice makes the fork's tracker resize the page window: a drag that moves this page
        // for the first time detaches it now (``CEFTabContentView/pageWillMoveInMotion()``). The flight recorder (DEBUG and
        // bench builds) keeps the page this sends its new size (``ResizeStepTimes/notePage(_:width:height:)``).
        if newSize != frame.size {
            (superview as? CEFTabContentView)?.pageWillMoveInMotion()
            if let browser = layerHosting.browser { ResizeStepTimes.notePage(browser, width: newSize.width, height: newSize.height) }
        }
        super.setFrameSize(newSize)
        // After super: the fork's tracker resized the page window in the frame notice, so its compositor has the new
        // size the window's resize fence asks for (fork API 32, ``CEFLayerHosting/pageViewResized()``).
        if !wasEmpty, newSize.width > 0, newSize.height > 0 {
            layerHosting.pageViewResized()
            inTree.pageViewResized()
        }
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        if newOrigin != frame.origin { (superview as? CEFTabContentView)?.pageWillMoveInMotion() }
        super.setFrameOrigin(newOrigin)
    }

    /// Once the page's own background is known (`pageBackdrop`) the page area takes it, so the gap beside a page that is
    /// still at its last, smaller frame shows the page's color in every motion frame (m20 item 1: a key resize, a drag, a
    /// spring and the window's live resize); at rest the page covers it. Before that it follows the shared pane ground,
    /// clear over Liquid Glass so the window backdrop shows. Under a see-through page (`pageSeeThrough`) it paints nothing.
    private func updateBackground() {
        if pageSeeThrough {
            layer?.backgroundColor = nil
            return
        }
        if let pageBackdrop {
            layer?.backgroundColor = pageBackdrop
            return
        }
        performWithTheme {
            layer?.backgroundColor = Palette.paneFill.cgColor
        }
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        }
    }

    /// Read by the fork (`-cmuxOcclusionRects`, NSArray of NSValue NSRect)
    /// on every geometry update, so window rects convert at the current
    /// position.
    @objc func cmuxOcclusionRects() -> NSArray {
        Self.trackerStats.occlusionReads += 1
        // The fork reads these first on every update of a shown page.
        let geometry = CEFHostGeometry(of: self)
        readGeometry = geometry
        readPlacement = PlacementKey(of: self)
        return occlusionMemoValue(for: geometry).bridged
    }

    /// Read by the fork (`-cmuxClipPath`) on every geometry update: the
    /// pane's rounded clip and the window's rounded corners, so no square
    /// page corner shows past either. Nil when the page is a plain rect.
    /// The same path object comes back until the shape changes; the fork
    /// only reads it (it maps a copy to screen coordinates).
    @objc func cmuxClipPath() -> NSBezierPath? {
        Self.trackerStats.clipReads += 1
        layerHosting.trackerDidRead()
        return clipShape().bezier
    }

    /// Read by the fork (`-cmuxHoldsPageWindow`) on every update of its page window's window path: while this view's
    /// in-tree hosting owns the page window (``CEFInTreeHosting/holdsPageWindow``) the fork never orders that window
    /// in over this view. Chromium shows a new page window inside its creation, and the in-tree request runs only at
    /// the end of that turn, so an empty page window showed for a frame at each page creation, and again when in-tree
    /// hosting ended. An engine without the fork change never asks.
    @objc func cmuxHoldsPageWindow() -> Bool {
        inTree.holdsPageWindow
    }

    /// The pane's rounded clip, the column strip's clip and the window's corners, in this view.
    var pageClip: CGPath? { clipShape().path }

    /// ``pageClip`` in window coordinates, the shape the page window's mask shows on screen; nil
    /// when the page is a plain rectangle. A page clipped away entirely gets an empty path.
    var pageClipInWindow: CGPath? {
        guard let clip = pageClip else { return nil }
        let origin = convert(NSPoint.zero, to: nil)
        let unitX = convert(NSPoint(x: 1, y: 0), to: nil)
        let unitY = convert(NSPoint(x: 0, y: 1), to: nil)
        var toWindow = CGAffineTransform(a: unitX.x - origin.x, b: unitX.y - origin.y,
                                         c: unitY.x - origin.x, d: unitY.y - origin.y, tx: origin.x, ty: origin.y)
        return clip.copy(using: &toWindow)
    }

    /// The last clip shape and what it was worked out from. The fork reads
    /// the clip and the occlusion rects on every geometry update, several
    /// times per display frame while a pane moves, and also on window moves,
    /// key changes and occlusion changes that move nothing. The path
    /// operations run only when the bounds, a clip or a cutout changed; the
    /// walk of the ancestors that finds those still runs on every read.
    private var clipMemo: ClipMemo?

    private struct ClipMemo {
        let inputs: CEFClipShape.Inputs
        let path: CGPath?
        /// `path` for the fork; nil when the page is a plain rect, and when it
        /// shows nothing: a page clipped away entirely is hidden by an occlusion
        /// hole over all of it (`allOcclusionRects`), the fork's documented way
        /// to keep a page from showing.
        let bezier: NSBezierPath?
    }

    /// The fork asks for the same occlusion array several times while a page
    /// settles. Keep both the normalized rectangles and their Objective-C
    /// bridge for the geometry they were worked out from: the host's bounds,
    /// its ancestors' clips and cutouts, its own holes and the window's
    /// overlays over it (`CEFHostGeometry`, read anyway on every fork read).
    /// A frame or ancestor change AppKit reports to the fork directly, with
    /// no `postGeometryChange`, still gives a different key and a fresh build.
    private struct OcclusionMemo {
        let geometry: CEFHostGeometry
        let rects: [CGRect]
        let bridged: NSArray
    }

    private var occlusionMemo: OcclusionMemo?

    private func clipShape() -> ClipMemo {
        let started = CEFTrackerStats.now()
        defer { Self.trackerStats.clipSeconds += CEFTrackerStats.now() - started }
        let inputs = CEFClipShape.Inputs(around: self)
        if let clipMemo, clipMemo.inputs == inputs {
            Self.trackerStats.clipHits += 1
            return clipMemo
        }
        Self.trackerStats.clipBuilds += 1
        let path = inputs.path
        let bezier = CEFClipShape.showsNothing(path) ? nil : path.map { NSBezierPath(cgPath: $0) }
        let memo = ClipMemo(inputs: inputs, path: path, bezier: bezier)
        clipMemo = memo
        return memo
    }

    /// The chrome's rects plus the window's interactive overlays over this
    /// view, in this view's coordinates.
    var allOcclusionRects: [CGRect] {
        occlusionMemoValue(for: CEFHostGeometry(of: self)).rects
    }

    private func occlusionMemoValue(for geometry: CEFHostGeometry) -> OcclusionMemo {
        if let memo = occlusionMemo, memo.geometry == geometry {
            Self.trackerStats.occlusionHits += 1
            return memo
        }
        let started = CEFTrackerStats.now()
        defer { Self.trackerStats.occlusionSeconds += CEFTrackerStats.now() - started }
        Self.trackerStats.occlusionBuilds += 1
        let rects: [CGRect]
        if CEFClipShape.showsNothing(pageClip), !bounds.isEmpty {
            rects = [bounds]
        } else {
            var normalized = occlusionRects
            if let provider = window as? any BrowserWindowOcclusionProviding {
                for rect in provider.browserOcclusionRectsInWindow {
                    let local = convert(rect, from: nil).intersection(bounds)
                    if !local.isNull, !local.isEmpty { normalized.append(local) }
                }
            }
            rects = Self.outermost(normalized)
        }
        let memo = OcclusionMemo(geometry: geometry, rects: rects, bridged: rects.map { NSValue(rect: $0) } as NSArray)
        occlusionMemo = memo
        return memo
    }

    /// `rects` without those inside another (one of equal rects stays): a
    /// hole inside a hole, such as the error page's in the New Tab page's,
    /// would cancel it in an even-odd mask and show the page there again.
    static func outermost(_ rects: [CGRect]) -> [CGRect] {
        rects.enumerated().filter { index, rect in
            !rects.enumerated().contains { other, outer in
                other != index && outer.contains(rect) && (outer != rect || other < index)
            }
        }.map(\.element)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow(); updateBackground()
        // The fork's tracker re-places the page on this view's frame notices and its ancestors'. A resize drag
        // keeps the pane views' notices for its end (`FrameNoticeHold`): a move they did not post reaches the fork
        // here, once (the window's page update in the same frame then finds the fork's read current).
        enclosingFrameNoticeReaders?.add(self) { [weak self] in self?.pagesNeedUpdate(force: false) }
        postCoalescer.flush()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        windowObserver = nil
        cardClipArea?.chromeClipReaders.remove(self)
        cardClipArea = nil
        readGeometry = nil
        readPlacement = nil
        invalidateOcclusionMemo()
        // A resize-wait tunable edit made while out of a window applies (CEFResizeSyncDeadline).
        layerHosting.windowDidChange()
        guard let window else { return }
        let area = superview.flatMap { parent in
            sequence(first: parent, next: \.superview).first { $0 is PaneContentAreaView } as? PaneContentAreaView
        }
        if let area {
            cardClipArea = area
            area.chromeClipReaders.add(self) { [weak self] in self?.pagesNeedUpdate(force: false) }
        }
        windowObserver = NotificationCenter.default.addObserver(forName: Notification.Name.browserChildWindowPagesNeedUpdate, object: window, queue: .main) { [weak self] note in
            let force = note.userInfo?[browserPagesForceUpdateKey] as? Bool ?? false
            let geometryOnly = note.userInfo?[browserPagesGeometryOnlyKey] as? Bool ?? false
            MainActor.assumeIsolated { self?.pagesNeedUpdate(force: force, geometryOnly: geometryOnly) } // main-proof: observer on queue: .main
        }
    }

    /// What the fork read on its last update of this page (`cmuxOcclusionRects`);
    /// nil before its first read and after a window change.
    private var readGeometry: CEFHostGeometry?

    /// The window asks its pages to re-apply their geometry (the divider lines
    /// or the sidebar moved, a clip or corner changed, the window moved). The
    /// fork is told only when what it reads changed since its last read: on a
    /// motion frame the static pages have nothing to re-place, re-clip or
    /// re-mask (Lawrence 2026-10-23: splits lag more with Chromium pages).
    /// `force`: a page window moved by something other than the fork must be
    /// put back over its host even though the host did not move.
    /// `geometryOnly`: a layout motion frame that changed no clip shape (`browserPagesGeometryOnlyKey`); a page whose
    /// ``PlacementKey`` is the one the fork last read works out no geometry then (O(moved pages) builds per frame).
    func pagesNeedUpdate(force: Bool, geometryOnly: Bool = false) { // perf-hot: 0.05ms cef-geometry (every page, every motion frame)
        // A page parked away comes back when its view does (`CEFLayerHosting.isParkedAway`): its geometry no fork reads.
        if layerHosting.isParkedAway { layerHosting.placementChanged() }
        // In tree the page is this view's own subview: the fork's update of it (`-updateDetached`) reads no occlusion or
        // clip, and the fork already observes the frame notices of this view and its ancestors and the window's move,
        // resize and screen notices itself. Since cef-157.0.0-cmux.59 it queues that update to one pass per run-loop
        // turn, before the Core Animation commit, and moves the hidden Browser's headless widget only once the rect
        // has rested 100 ms (at least every 500 ms; input, the end of a live resize, page focus and the active call
        // bring it up to date first: the fork's CMUX.md G5). A post here only queued that update (a headless window
        // frame and a Views layout of the hidden Browser view) once more per page per motion frame. A show
        // (`CEFPaneHost.showBrowser`) and a spring's landing (`paneMotionSettled`) still post.
        if inTree.isInTree, !force {
            Self.trackerStats.inTreeGeometrySkips += 1
            return
        }
        // A page the fork last read hidden that is still hidden has nothing new, whatever moved: a hidden workspace's
        // pages stay in the window (`WindowRootView.withdraw`) and hear every motion frame of the shown one. Without
        // this each built its whole key per frame, so a 9-pane divider drag cost O(pages of every workspace)
        // (instant-splits: s9-browser-w30 divider_drag 1520 ms against 820 ms at w1). Shown again, the key it last
        // read (hidden) differs and it works out its geometry in full.
        if !force, readPlacement?.hidden == true, readGeometry?.hidden == true, isHiddenOrHasHiddenAncestor {
            Self.trackerStats.geometrySkips += 1
            return
        }
        let key = PlacementKey(of: self)
        if geometryOnly, !force, readGeometry != nil, key == readPlacement {
            Self.trackerStats.geometrySkips += 1
            return
        }
        let now = CEFHostGeometry(of: self)
        readPlacement = key
        guard force || readGeometry != now else {
            Self.trackerStats.geometrySkips += 1
            return
        }
        postGeometryChange()
        // The post hands the fork its update, which it applies in the turn's pass before the Core Animation commit
        // (cef-157.0.0-cmux.59, CMUX.md G5); a hidden or not yet created page reads nothing then, so what it was
        // told is recorded here (a still hidden page has nothing new).
        readGeometry = now
        readPlacement = key
    }

    /// The inputs of ``CEFHostGeometry`` that a layout motion frame can change without changing a clip shape: the
    /// host's rect in its window, the window's frame and scale, the hidden state, the host's own occlusion and the
    /// window's occluders over it. The clip inputs and the ancestors' visible rect change only with a clip shape (a
    /// strip clip, corners, padding), whose requests carry no `geometryOnly` and work the geometry out in full.
    struct PlacementKey: Equatable {
        var inWindow: CGRect
        var windowFrame: CGRect
        var scale: CGFloat
        var hidden: Bool
        var occlusion: [CGRect]
        var rounded: [CEFClipShape.RoundedRect]
        var windowOcclusion: [CGRect]

        init(of view: CEFHostView) {
            CEFHostView.trackerStats.placementKeys += 1
            let window = view.window
            let inWindow = view.convert(view.bounds, to: nil)
            self.inWindow = inWindow
            windowFrame = window?.frame ?? .zero
            scale = window?.backingScaleFactor ?? 0
            hidden = view.isHiddenOrHasHiddenAncestor
            occlusion = view.occlusionRects
            rounded = view.roundedOcclusions
            windowOcclusion = ((window as? any BrowserWindowOcclusionProviding)?.browserOcclusionRectsInWindow ?? []).compactMap { rect in
                let shared = rect.intersection(inWindow)
                return shared.isNull || shared.isEmpty ? nil : shared
            }
        }
    }

    /// The ``PlacementKey`` of the geometry the fork last read (or was told); nil when unknown.
    var readPlacement: PlacementKey?

    func invalidateOcclusionMemo() {
        occlusionMemo = nil
    }

    /// What the fork's tracker read from host views so far (`debug.cef` `tracker`).
    static var trackerStats = CEFTrackerStats()

    /// `CmuxParentViewGeometryDidChange` in the fork.
    static let geometryDidChange = Notification.Name("CmuxParentViewGeometryDidChange")
}

/// A CEF tab's `contentView`. All tabs of a pane share one Chromium window,
/// so the container only borrows the pane's `CEFHostView` while it is in a
/// window.
final class CEFTabContentView: NSView, PaneMotionSettling, PaneResizeGestureFollowing {
    weak var tab: CEFTab?
    /// AppKit can invoke `resizeSubviews(withOldSize:)` and then `layout()` for the same pane size.
    /// The resize callback already lays out every child, so the immediately following layout pass
    /// would repeat the Chromium geometry and occlusion work.
    private var layoutAfterResizePending = false
    private var layoutAfterResizeSize: CGSize = .zero
    private var layoutAfterResizeGeneration = 0
    private var layoutInvalidationGeneration = 0
    private(set) var layoutContentInvocationCount = 0
    /// The page's size through a person's resize drag (`paneResizeGestureDidChange`) or a key resize's hold
    /// (``holdPage(for:)``); nil otherwise.
    private(set) var heldPageSize: CGSize?
    /// The edges a key resize's hold keeps the page on (FRAME OWNER S3); nil: a drag's top-leading corner.
    var pageMotionHold: PaneMotionHold?
    /// The key resize's hold keeps the page on the page area's top-left corner, as a drag does
    /// (set when a key hold begins).
    var pageHoldTopLeft = false
    /// The page windows told of a page sync (a resize-sync drag, or an S5 key resize or drag: `CEFTabContentView+PageSync`),
    /// to tell its end wherever the page is by then; empty otherwise.
    var syncedDragHostings: [CEFLayerHosting] = []
    /// Why this container's page windows wait for their frame at each pane size now; empty: they do not.
    var pageSyncReasons: Set<CEFPageSyncReason> = []
    /// The page window this container told of a resize motion (a divider drag), to tell its end wherever the
    /// page is by then (``CEFLayerHosting/resizeMotion(active:)``); nil otherwise.
    var motionHosting: CEFLayerHosting?
    /// A divider drag began and this container's page has not moved in it yet: its window detaches at its first move
    /// (``pageWillMoveInMotion()``), so a page whose pane the drag never moves is never detached and attached again.
    var paneMotionAwaitsMove = false
    /// The page's rect in its window at the drag's press: a geometry post detaches the page only once it differs.
    var paneMotionStartRect: CGRect?
    /// A split's, close's or zoom's spring found the page holding the keys: its window stays a page window through the
    /// motion, and the page waits at the size it rests at instead of laying out at every frame's size
    /// (``CEFTabContentView/paneMotionWillRest(sizeChange:)``). True from the spring's start to its landing or first retarget.
    var pageRestHold = false
    /// The sidebar's slide (``ContentAreaMotionHosting``) found this page at rest, with `DesignSettings.sideSlidePageHold`
    /// on: the page keeps the size it had when the slide began and lays out once at the landing
    /// (``holdPageForContentAreaMotion()``, ``paneMotionDidSettle()``). True from the slide's first layout to its landing.
    var pageSlideHold = false
    /// The size the page took ahead of its pane's next layout commit, with the resize fence off
    /// (`CEFTabContentView+PaneCommit`); nil otherwise. The page holds it (``heldPageSize``) until this view takes a
    /// new size (the commit showed), the change goes, or its wait lets it go.
    var commitAheadSize: CGSize?
    /// The wait for the page's layout at ``commitAheadSize``; nil when none runs.
    var commitWait: CEFCommitPageWait?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // Not flipped, like CEFHostView, so occlusion rects in this view's
    // coordinates are also valid in the host view that fills it.

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        tab?.pageThemeDidChange()
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        leavePaneResize(for: newSuperview)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let wasEmpty = bounds.isEmpty
        super.setFrameSize(newSize)
        // The pane's commit showed: the page has the size it took ahead (or lays out at this one).
        if commitAheadSize != nil { endCommitAhead() }
        tab?.deviceEmulationViewDidResize()
        tab?.pageWindowHostDidResize(wasEmpty: wasEmpty)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            leaveCommitAhead()
            dropHold()
            // A container leaving the window (its tab closed or moved mid-resize) may never hear the resize's end.
            endAllPageSync()
            paneMotion(active: false)
        }
        guard let tab else { return }
        tab.pageThemeDidChange()
        // A tab parked hidden in its pane (PaneContentView+Parking) shows
        // when it is unhidden, not when it enters the window.
        if window != nil, !isHiddenOrHasHiddenAncestor {
            tab.contentDidAppear(in: self)
        } else {
            tab.contentDidDisappear()
        }
    }

    /// The pane parked this tab (another tab of the pane shows): it lets the
    /// shared host view go, as when it leaves the window, at no window move.
    override func viewDidHide() {
        super.viewDidHide()
        leaveCommitAhead()
        dropHold(keepingKeyHold: true)
        refreshSyncedDrag()
        tab?.contentDidDisappear()
    }

    /// The pane shows this parked tab again: it takes the host view.
    override func viewDidUnhide() {
        super.viewDidUnhide()
        guard let tab, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        refreshSyncedDrag()
        tab.pageThemeDidChange()
        tab.contentDidAppear(in: self)
        resumePageHold()
    }

    override func layout() {
        super.layout()
        if layoutAfterResizePending, bounds.size == layoutAfterResizeSize,
           layoutInvalidationGeneration == layoutAfterResizeGeneration {
            layoutAfterResizePending = false
            return
        }
        layoutAfterResizePending = false
        layoutContent()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layoutContent()
        layoutAfterResizePending = true
        layoutAfterResizeSize = bounds.size
        layoutAfterResizeGeneration = layoutInvalidationGeneration
        AfterFrameCommit().run { [weak self] in
            self?.layoutAfterResizePending = false
        }
    }

    /// Marks a layout request so a resize callback cannot consume a later state change's layout pass.
    func requestLayout() {
        layoutInvalidationGeneration &+= 1
        needsLayout = true
    }

    /// The page (the pane's shared `CEFHostView` and the snapshot) takes
    /// the page frame; a docked DevTools and its divider take the rest.
    func layoutContent() {
        layoutContentInvocationCount += 1
        // DevTools can open, close or change dock while the drag is already active.
        refreshSyncedDrag()
        // DevTools docked, a side panel or a device fit came up mid-drag: they lay out as before.
        if heldPageSize != nil, !pageCanHold { dropHold() }
        holdPageForContentAreaMotion()
        let frames = tab?.devToolsController.frames(in: bounds)
            ?? CEFDevToolsLayout.Frames(page: bounds, devTools: .zero, line: .zero, grab: .zero)
        let devToolsHost = tab?.devToolsController.views?.host
        // A fit (cx-qby5j) shows the page in its presented rect inside the frame view.
        let emulation = tab?.deviceEmulation
        // The frame stays under the host view (the pane host is re-added at the bottom on a tab switch).
        if let frame = subviews.first(where: { $0 is BrowserFitFrameView }), subviews.first !== frame {
            addSubview(frame, positioned: .below, relativeTo: nil)
        }
        // With a side panel, Chromium's window holds the panel and the page, so the host keeps the page frame.
        // DevTools device mode places the page itself (the fit yields until it ends).
        // In a DevTools window the page keeps its full frame, but the fit still yields.
        let deviceMode = tab?.devToolsController.deviceModeOn ?? false
        let fitPage = tab?.sidePanel.state == nil && !deviceMode ? emulation?.presentedRect(in: pageViewportFrame) : nil
        var placed: [(view: NSView, frame: CGRect)] = []
        for subview in subviews {
            let frame: CGRect
            if let fitFrame = subview as? BrowserFitFrameView {
                frame = pageViewportFrame
                if let fitPage, let viewport = emulation.flatMap({ $0.viewport(in: $0.layoutArea(in: pageViewportFrame).size) }) {
                    let presented = fitPage.offsetBy(dx: -frame.minX, dy: -frame.minY)
                    fitFrame.update(emulation: emulation, presented: presented, layout: viewport.size, scale: viewport.scale)
                }
            } else if subview is SidePanelHeaderView {
                frame = tab?.sidePanel.headerFrame ?? .zero
            } else if subview === devToolsHost {
                frame = frames.devTools
            } else if subview is CEFDevToolsDivider {
                frame = frames.grab
            } else if fitPage == nil, let held = heldPageSize, subview === tab?.host.hostView {
                // A resize drag, or a key hold (the interim browser contract, `pageHoldTopLeft`): the page keeps its size
                // at the page frame's top-left corner, so it moves with the pane's leading and top edges (S3's key hold
                // without it: on the pane edges that do not move). The pane clips it (`CEFClipShape` and the fork's
                // visible rect read the held host), and the fork re-places its window with the host each motion frame
                // (`CEFHostView.pagesNeedUpdate`).
                let topLeft = PaneMotionHold(trailing: false, bottom: false)
                frame = (pageHoldTopLeft ? topLeft : pageMotionHold ?? topLeft).producerFrame(held, in: frames.page)
            } else {
                frame = fitPage ?? frames.page
            }
            placed.append((subview, frame))
        }
        // Occlusion first, then frames: a host whose frame changes gets ONE tracker update (its frame's notice reads both),
        // never a second one for the occlusion (S5, STATUS 13849: two updates per page window per motion frame).
        let hosts = placed.compactMap { $0.view as? CEFHostView }
        for host in hosts { host.beginFrameUpdate() }
        tab?.applyOcclusion(frames: Dictionary(placed.map { (ObjectIdentifier($0.view), $0.frame) }) { first, _ in first })
        for (subview, frame) in placed where subview.frame != frame { subview.frame = frame }
        for host in hosts { host.endFrameUpdate() }
        // DevTools or the side panel moved the page area without a resize of this view: refit.
        if let tab, let emulation, !deviceMode, emulation.viewport(in: emulation.layoutArea(in: pageViewportFrame).size) != tab.deviceEmulationViewport {
            tab.applyDeviceEmulation()
        }
    }

    /// The pane's layout spring landed (a split's new pane grown in, a close, a zoom): the page's spring motion ends
    /// (``endPaneSpring()``) and the shown page is placed and clipped at the landed frame (`CEFPaneHost.paneMotionSettled`).
    func paneMotionDidSettle() {
        endSlideHold()
        endPaneSpring()
        guard let tab, tab.host.hostView.superview === self else { return }
        tab.host.paneMotionSettled(tab)
    }

    /// A person's divider or edge drag began or landed (`ScreenContentView+ResizeGesture`). Chromium
    /// draws the page in another process, some frames after its window takes a size, so a page laid
    /// out at every drag frame trails the divider and catches up in steps. Through the drag the page
    /// keeps the size it had when the drag began: its window moves with the pane in the pane's own
    /// frame, the pane clips it (top-left anchored, never stretched), and a pane grown past it shows
    /// the page's own background beside it. It lays out once when the drag lands. Only a plain page
    /// holds: a docked DevTools, a side panel or a device fit lay out as before.
    ///
    /// With `dragResize` at `resizeSync` or `motion.frameOwner.pages` on (S5, fork API 27) the page lays out live
    /// and trails its pane: a page window over the pane (the page's, a docked DevTools') waits for its frame at the new
    /// size only when `CMUX_CEF_DRAG_RESIZE_SYNC_MS` gives it a deadline (`CEFLayerHosting.paneResizeDrag`).
    func paneResizeGestureDidChange(active: Bool) {
        guard active else {
            endPageSync(.drag)
            // A key resize's page hold (FRAME OWNER S3) is its pane's to end, not the drag's.
            if heldPageSize != nil, pageMotionHold == nil {
                dropHold()
                layoutContent()
            }
            // After the landing's layout: the page window comes back once, at the final size. A key hold still on (its
            // spring goes on) keeps the page attached, so the drag's share ends here too.
            paneMotion(active: false)
            return
        }
        endRestHold()
        // The detach waits for this page's first move in the drag (``pageWillMoveInMotion()``): with 9 panes a drag
        // moves 2 to 6, and the press detached all 9 page windows and the landing attached all 9 again.
        if motionHosting == nil {
            paneMotionAwaitsMove = true
            paneMotionStartRect = tab?.host.hostView.convert(tab?.host.hostView.bounds ?? .zero, to: nil)
        }
        beginPageSync(.drag)
    }

    /// The sidebar slides (its window's ``ContentAreaMotionHosting``), and every frame of it resizes this pane: with
    /// `DesignSettings.sideSlidePageHold` on, a page in no motion of its own keeps the size it has now, top-left on its
    /// pane and clipped, as a drag hold does, so Chromium lays out once at the landing and not in each slide frame (a
    /// page window resize and a relayout each: nightly c6ff12463 s9-browser-w30 side_open 739 ms, 42 resizes of 9
    /// pages). A page already holding, syncing or in a spring's rest hold is left as it is.
    func holdPageForContentAreaMotion() {
        guard DesignSettings.shared.sideSlidePageHold, !pageSlideHold, heldPageSize == nil, pageSyncReasons.isEmpty,
              (window as? any ContentAreaMotionHosting)?.isContentAreaInMotion == true, startPageHold() else { return }
        pageSlideHold = true
    }

    /// The slide landed (``paneMotionDidSettle()``): the page lays out once at its pane's final page area.
    func endSlideHold() {
        guard pageSlideHold else { return }
        pageSlideHold = false
        dropHold()
        layoutContent()
    }

    /// The page keeps the size it has now; false when it cannot (not a plain page here, no size, out of a window).
    @discardableResult
    func startPageHold() -> Bool {
        guard canStartPageHold, let tab else { return false }
        heldPageSize = tab.host.hostView.frame.size
        // The held page is cut at this view's edges: its layer here, and the page window by the
        // fork's visible rect, which follows every ancestor whose layer masks to its bounds.
        layer?.masksToBounds = true
        // A see-through page (a cmux page) shows the pane under it, so its gap does too.
        layer?.backgroundColor = tab.host.hostView.pageSeeThrough ? nil : tab.pageBackdropColor
        return true
    }

    /// The page lays out once at `size`, the size its pane's spring rests at, and keeps it to the landing: at the page
    /// area's top-left corner, clipped by this view, as a held page is. Again on a retarget. False when it cannot hold
    /// (not a plain page here, out of a window, no size).
    func holdPageAtRest(_ size: CGSize) -> Bool {
        guard size.width >= 1, size.height >= 1, heldPageSize != nil || startPageHold() else { return false }
        if heldPageSize != size {
            heldPageSize = size
            requestLayout()
        }
        return true
    }

    /// A page hold can begin now: none yet, in a window, a plain page with a size.
    var canStartPageHold: Bool {
        guard heldPageSize == nil, window != nil, pageCanHold, let size = tab?.host.hostView.frame.size else { return false }
        return size.width > 0 && size.height > 0
    }

    /// A plain page shown here: no docked DevTools taking room, side panel or device fit, which place the page
    /// themselves. Views kept hidden after an unreported DevTools open take no room (#32253): the page still holds.
    var pageCanHold: Bool {
        guard let tab else { return false }
        return tab.host.hostView.superview === self && !tab.devToolsController.reservesRoom
            && !(tab.devToolsController.deviceModeOn && tab.devToolsController.views != nil)
            && tab.sidePanel.state == nil && tab.deviceEmulation == nil
    }

    /// Lets go of a held page size; the next layout gives the page its frame. `keepingKeyHold`: a key resize's hold stays
    /// asked for, and the page holds again when it shows (`resumePageHold`).
    func dropHold(keepingKeyHold: Bool = false) {
        if !keepingKeyHold { pageMotionHold = nil }
        // A hide or reparent drops a spring's rest hold too: the page's next spring decides afresh.
        pageRestHold = false
        pageSlideHold = false
        guard heldPageSize != nil else { return }
        heldPageSize = nil
        layer?.masksToBounds = false
        layer?.backgroundColor = nil
        requestLayout()
    }

    /// Adds the fit frame under the page for a fit and removes it otherwise.
    func updateFitFrame() {
        let current = subviews.first { $0 is BrowserFitFrameView }
        if tab?.deviceEmulation?.fit != nil, current == nil {
            addSubview(BrowserFitFrameView(), positioned: .below, relativeTo: subviews.first)
        } else if tab?.deviceEmulation?.fit == nil, let current {
            current.removeFromSuperview()
        }
        requestLayout()
    }
}

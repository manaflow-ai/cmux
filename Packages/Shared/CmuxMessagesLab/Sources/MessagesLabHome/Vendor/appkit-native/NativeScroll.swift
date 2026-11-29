import AppKit

/// The transcript's scrolling is AppKit's: an NSScrollView owns the events
/// (trackpad phases, momentum, mouse wheel, scroller, keyboard and
/// accessibility scrolling), the elastic edges and responsive scrolling. The
/// shared window view keeps its transcript layer tree (row layers, additive
/// springs in window space, the clip mask); its scroll offset is the clip
/// view's bounds origin, the same bounds-origin mechanism NSClipView uses for
/// its own layer, applied in the same transaction.
///
/// Coordinates: the scroll view fills the window under the titlebar with
/// AppKit's automatic top inset T (so the titlebar's scroll edge effect covers
/// the transcript). Document coordinates are the shared content coordinates;
/// the shared list starts `shift` = 80 pt above the window, so the clip view's
/// bounds origin is `contentOffset + shift`. The document view's frame spans
/// `minOffset + shift + T ... contentHeight`, so AppKit's allowed range
/// (document top minus the inset, document bottom minus the clip height) is
/// exactly the shared `minOffset ... pinnedOffset`, and AppKit's own
/// constraint and elasticity apply at the oldest loaded row and at the pin.
///
/// Scrolling is AppKit's (user decision): nothing here shapes the motion.
///
/// Two directions:
/// - clip view moves (user, momentum, rubber band) -> `collection.contentOffset`
///   and `userScrolled()` (paging, pin state, thumb, morph shift);
/// - the shared code moves the offset (pin on send, rebase on prepend, jumps)
///   -> `collection.delegate` (this bridge) sets the clip view's origin and
///   the document frame before the window view handles the change.
class TranscriptScrollView: NSScrollView, UIScrollViewDelegate {
    let clip = TranscriptClipView()
    let document = TranscriptDocumentView()
    private(set) weak var demo: MessagesWindowView?
    private var applyingClip = false
    /// > 0 while the model drives the clip view (nested: layout, tile, sync).
    private var applyingModel = 0
    private(set) var liveScrolling = false
    /// Counts for the bench (clip-to-model and model-to-clip syncs).
    static var clipSyncs = 0, modelSyncs = 0
    /// cmux: the clip origin the model last set or took from a move: a bounds notice at this origin is no move.
    private var knownOrigin: CGFloat?

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        backgroundColor = .clear
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = true
        scrollerStyle = .overlay
        autohidesScrollers = true
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .allowed
        // No automatic titlebar inset: the scroll view starts below the
        // titlebar (no scroll edge effect, user decision R76).
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsetsZero
        clip.drawsBackground = false
        clip.postsBoundsChangedNotifications = true
        contentView = clip
        documentView = document
        verticalScroller = SequenceScroller()
        let nc = NotificationCenter.default
        // a block observer on queue: .main (inline for the clip's post on main), not a selector:
        // a selector into this main-actor view trapped on a post off main . Tokens kept and removed.
        observers = [
            nc.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] n in self?.clipMoved(n) },
            nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: self, queue: nil) { [weak self] _ in self?.setLive(true) },
            nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: self, queue: nil) { [weak self] _ in self?.setLive(false) },
        ]
    }
    required init?(coder: NSCoder) { fatalError() }
    private var observers: [NSObjectProtocol] = []
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    /// The shared window view's transcript list (a layer-only scroll view).
    var collection: UIScrollView? { demo?.collection }

    /// cmux: a wheel or trackpad event over the transcript: true when the open thread view took it.
    /// While a thread or reply view is open, every wheel is the view's (it scrolls when taller than its
    /// space, MessagesWindowView.scrollThread) and the dimmed transcript under it never moves; with no
    /// view open the transcript takes the wheel as before.
    func routeThreadWheel(_ e: NSEvent) -> Bool {
        guard let demo, demo.threadOpen else { return false }
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * verticalLineScroll
        demo.scrollThread(by: dy)
        return true
    }

    /// cmux: the thread view's wheel route. A local monitor, not a scrollWheel(_:) override, so the
    /// transcript keeps responsive scrolling; only wheels over this scroll view (not the field above it).
    private var threadWheelMonitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, let m = threadWheelMonitor { NSEvent.removeMonitor(m); threadWheelMonitor = nil }
        guard window != nil, threadWheelMonitor == nil else { return }
        threadWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            guard let self, self.demo?.threadOpen == true, e.window === self.window, self.isUnderPointer(e) else { return e }
            return self.routeThreadWheel(e) ? nil : e
        }
    }

    /// cmux: the event's view is this scroll view or one of its subviews.
    private func isUnderPointer(_ e: NSEvent) -> Bool {
        guard let frameView = window?.contentView?.superview else { return false }
        return frameView.hitTest(e.locationInWindow)?.isDescendant(of: self) ?? false
    }

    func attach(_ demo: MessagesWindowView) {
        self.demo = demo
        // The window view stays the list's delegate through this bridge.
        demo.collection.delegate = self
        syncFromModel()
    }

    private func setLive(_ on: Bool) {
        liveScrolling = on
        if PacingLog.shared.isOn { PacingLog.shared.note(String(format: on ? "live-start %.6f" : "live-end %.6f", CACurrentMediaTime())) }
        guard let p = collection?.physics else { return }
        p.isTracking = on
        p.isDragging = on
        p.isDecelerating = on
        if !on { demo?.userScrolled() }
    }

    /// The shared transcript's layer host. It is a subview of the clip view
    /// (behind the document view, not in it), kept on the visible area: the
    /// titlebar's scroll edge effect blurs only what the scroll view itself
    /// renders above its backdrop (measured: with the rows behind the scroll
    /// view the pocket existed but blurred nothing).
    weak var pinnedContent: NSView? {
        didSet {
            guard let v = pinnedContent else { return }
            clip.addSubview(v, positioned: .below, relativeTo: document)
            pinContent()
        }
    }

    /// The pinned content sits on the window's area whatever the clip
    /// origin (same transaction as the clip's bounds change).
    func pinContent() {
        guard let v = pinnedContent, let host = superview else { return }
        let f = CGRect(origin: CGPoint(x: clip.bounds.minX - clip.frame.minX - frame.minX,
                                       y: clip.bounds.minY - clip.frame.minY - frame.minY), size: host.bounds.size)
        guard v.frame != f else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        v.frame = f
        CATransaction.commit()
    }

    /// Overlay scrollers always: the rows span the full window width under
    /// the scroller (a legacy scroller would narrow the clip view and cut the
    /// pinned rows).
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    /// The shared list's top above the scroll view's top (80 pt).
    var shift: CGFloat { -(collection?.frame.minY ?? 0) + frame.minY }

    // MARK: Clip view -> model

    private func clipMoved(_ n: Notification) {  // no selector
        if PacingLog.shared.isOn { logClip() }
        pinContent()
        guard applyingModel == 0, let demo, let cv = collection else { return }
        // cmux: the clip where the model left it is no move, even when the model's offset is past the document's
        // end (AppKit stopped the clip there in a resize, before the window view laid out at the new size).
        let origin = clip.bounds.origin.y
        guard origin != knownOrigin else { return }
        knownOrigin = origin
        let y = origin - shift
        guard y != cv.contentOffset.y else { return }
        TranscriptScrollView.clipSyncs += 1
        applyingClip = true
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let before = cv.contentOffset.y
        cv.contentOffset = CGPoint(x: 0, y: y)
        // The list rounds to its pixel grid; anything more is a rebase inside the move (a page
        // evicted or landed above): its coordinates changed, so the move shows at once.
        if abs(cv.contentOffset.y - onGrid(y)) <= 0.01 { paceClipMove(from: before, to: cv.contentOffset.y) }
        // The window view handles a scroll as the user's when the list is
        // tracking or decelerating (live scroll); scroller drags, keyboard
        // and accessibility scrolling are the user's too.
        if !liveScrolling { demo.userScrolled() }
        CATransaction.commit()
        applyingClip = false
        // The list rounds to the pixel grid; keep the clip view on it too.
        if cv.contentOffset.y != y { pushOffset() }
        if let sel = document.controller?.selection, sel.showsHighlight { sel.refresh() }
    }

    /// Scroll diagnostics in the pacing log (rig takes only): each clip move with the host time,
    /// the origin, the current event's phases and timestamp, and whether a live scroll runs.
    private func logClip() {
        let e = NSApp.currentEvent
        let ev = e.map { $0.type == .scrollWheel ? String(format: "wheel %.6f p%lu m%lu %.2f", $0.timestamp, $0.phase.rawValue, $0.momentumPhase.rawValue, $0.scrollingDeltaY) : "type\($0.type.rawValue) " + String(format: "%.6f", $0.timestamp) } ?? "none"
        PacingLog.shared.note(String(format: "clip %.6f %.3f live%ld paces %ld ", CACurrentMediaTime(), clip.bounds.origin.y, liveScrolling ? 1 : 0, paceMotions.count) + ev + (Thread.isMainThread ? "" : " offmain"))
    }

    // MARK: Display-rate pacing after the lift

    /// After the fingers lift, AppKit's own momentum and elastic settle move the clip view only
    /// every 16.7 ms on a 120 Hz display (pacing log clip lines, drain window 2026-10-11: no event
    /// after the lift's phase-ended one, which stays `NSApp.currentEvent`), while it follows the
    /// fingers on every frame. The transcript then showed a new picture every other frame for about
    /// 0.3 s after a lift; Messages (UIKit, its own deceleration) shows one every frame. So while
    /// AppKit's samples come n = 2...4 frames apart after the lift, each sample's move is shown
    /// over n frames by the render server: an additive linear animation of the rows' translation
    /// from the move (they show where they were) to 0, n frames long, on the transcript layer and
    /// the page followers (the page slide's key). The model offset is AppKit's at every moment and
    /// each motion ends on it within n frames, so the path and the end are AppKit's (at most one
    /// sample late). Steps made by main-thread commits on display-link ticks in between did not
    /// reach the screen as their own frames (same drain window: 58-67 new of 97 against 57-58).
    /// Finger frames, wheel clicks and the app's own moves (pin, jumps, pages, rebases) show at
    /// once. `--no-lift-pacing`: off (A/B).
    static let liftPacing = !ProcessInfo.processInfo.arguments.contains("--no-lift-pacing")
    static let paceKey = "messageslab.liftPace."
    /// > 0 while the app itself moves the clip view (page, jump): not paced.
    private var appMove = 0
    /// Host time of the last clip move, and the running pace motions (key, end time, move).
    private var lastClipTime: CFTimeInterval = 0
    private var paceMotions: [(key: String, end: CFTimeInterval, move: CGFloat)] = []
    private var paceSerial = 0

    private var frameInterval: CFTimeInterval {
        1.0 / Double(max(60, window?.screen?.maximumFramesPerSecond ?? 120))
    }

    /// The move comes from a finger-down event (the gesture itself, shown at once): the current
    /// event is a scroll with a finger phase, made within the last two frames (an older one is the
    /// last finger event still current while AppKit moves on its own).
    private func fingerPhase(_ e: NSEvent?) -> Bool {
        guard let e, e.type == .scrollWheel, !e.phase.intersection([.began, .changed, .stationary, .mayBegin]).isEmpty else { return false }
        return ProcessInfo.processInfo.systemUptime - e.timestamp < 2 * frameInterval
    }

    /// The list (in the clip move's transaction) moved from `old` to `y`.
    private func paceClipMove(from old: CGFloat, to y: CGFloat) {
        let now = CACurrentMediaTime(), dt = frameInterval
        // Int() traps on NaN or infinity (a 0 or NaN dt on the first move); the 2...4 frame test is unchanged.
        let frames = ((now - lastClipTime) / dt).rounded()
        let n = frames.isFinite ? CrashGuard.int(min(max(frames, 0), 1_000), in: 0...1_000) : 0
        lastClipTime = now
        guard Self.liftPacing, appMove == 0, liveScrolling, (2...4).contains(n), !fingerPhase(NSApp.currentEvent), let demo else {
            if appMove > 0 { lastClipTime = 0 }
            return
        }
        let d = y - old
        guard abs(d) > 0.01 else { return }
        paceSerial += 1
        let key = Self.paceKey + String(paceSerial)
        let duration = Double(n) * dt
        // When this motion ends (event-driven: set before the animations, so the transaction's
        // completion waits for them): the overscan of the motions still running.
        CATransaction.setCompletionBlock { [weak self] in
            self?.paceMotions.removeAll { $0.key == key }
            self?.updatePaceOverscan()
        }
        for l in [demo.collection.layer] + demo.pageFollowers {
            let a = CABasicAnimation(keyPath: "sublayerTransform.translation.y")
            a.fromValue = Double(d)
            a.toValue = 0.0
            a.isAdditive = true
            a.duration = duration
            a.timingFunction = CAMediaTimingFunction(name: .linear)
            a.beginTime = l.convertTime(now, from: nil)
            a.fillMode = .backwards
            l.add(a, forKey: key)
        }
        paceMotions.append((key, now + duration, d))
        updatePaceOverscan()
    }

    /// The recycler keeps the rows the running motions still show behind the offset (the trailing
    /// edge: above the view when the offset grew, below it when it shrank); 0 when none runs.
    private func updatePaceOverscan() {
        guard let r = collection as? RowRecycler else { return }
        let up = paceMotions.reduce(0) { $0 + max(0, $1.move) }, down = paceMotions.reduce(0) { $0 + max(0, -$1.move) }
        r.paceOverscanTop = up.rounded(.up)
        r.paceOverscanBottom = down.rounded(.up)
    }

    /// A page or a jump: the rows show the model offset now (other app moves, such as a pin or a
    /// page landing's rebase, let the running motions end: at most 4 frames, and a rebase keeps the
    /// picture where it was, so the window-space motions stay right).
    func endPace() {
        guard !paceMotions.isEmpty, let demo else { return }
        for m in paceMotions { for l in [demo.collection.layer] + demo.pageFollowers { l.removeAnimation(forKey: m.key) } }
        paceMotions = []
        updatePaceOverscan()
    }

    /// The list's pixel grid (the shim rounds `contentOffset` with the same scale: its window view's, cx-3cb view-scale).
    private func onGrid(_ v: CGFloat) -> CGFloat {
        let s = max(1, demo?.renderScale ?? DisplayScale.current)
        return (v * s).rounded() / s
    }

    // MARK: Model -> clip view

    /// UIScrollViewDelegate: the list's offset changed (either direction).
    func scrollViewDidScroll(_ sv: UIScrollView) {
        if !applyingClip { syncFromModel() }
        demo?.scrollViewDidScroll(sv)
    }

    /// Document extent and clip origin from the shared layout. Cheap; called
    /// after every engine action and every model offset change.
    func syncFromModel() {
        guard let demo else { return }
        let top = demo.minOffset + shift + contentInsets.top, contentH = demo.layout.collectionViewContentSize.height
        let f = NSRect(x: 0, y: top, width: bounds.width, height: max(1, contentH - top))
        applyingModel += 1
        if document.frame != f { document.frame = f }
        applyingModel -= 1
        pushOffset()
        knownOrigin = clip.bounds.origin.y // cmux
    }

    /// cmux: the offset the model last pushed and where AppKit left the clip for it, with the document and clip
    /// heights that decide that place. A push of the same offset into the same geometry, the clip still there, is no
    /// move: pinned to the bottom, the offset is past the document's end and AppKit stops the clip short of it, and
    /// each key set the origin again, marking the window's tracking areas dirty (a walk of every view in the next
    /// display; HomeKeyTranscriptSyncTests).
    private var pushed: (target: CGFloat, origin: CGFloat, document: CGFloat, clip: CGFloat)?

    private func pushOffset() {
        guard let cv = collection else { return }
        let y = cv.contentOffset.y + shift
        guard clip.bounds.origin.y != y else { return }
        if holdsBottomSettle(target: y) { return }
        if let p = pushed, p.target == y, p.origin == clip.bounds.origin.y, p.document == document.frame.height,
           p.clip == clip.bounds.height { return }
        TranscriptScrollView.modelSyncs += 1
        applyingModel += 1
        clip.setBoundsOrigin(NSPoint(x: 0, y: y))
        knownOrigin = clip.bounds.origin.y // cmux: AppKit can stop it short of `y`
        pushed = (y, clip.bounds.origin.y, document.frame.height, clip.bounds.height)
        reflectScrolledClipView(clip)
        pinContent()
        applyingModel -= 1
    }

    /// cmux (ask-f2414f5c8e): the person scrolled to the bottom and AppKit's rubber band carried the clip past it.
    /// That pins the transcript, and the next change while the Chief works (a row, the typing dots, the working
    /// line) put the clip back on the bottom at once: the band's settle cut short, a jolt up of a few points.
    /// While the person's scroll, or the settle after it, is past the bottom and the model wants the bottom too,
    /// AppKit lands there itself; the model follows from the clip moves (`clipMoved`).
    private func holdsBottomSettle(target: CGFloat) -> Bool {
        let b = clip.bounds, d = clip.documentRect, i = clip.contentInsets
        let e = NSApp.currentEvent
        let wheelAge = e.flatMap { $0.type == .scrollWheel ? ProcessInfo.processInfo.systemUptime - $0.timestamp : nil }
        return Self.holdsBottomSettle(clipY: b.minY, target: target, bottomY: d.maxY + i.bottom - b.height,
                                      live: liveScrolling, wheelAge: wheelAge)
    }

    /// Pure, for tests: hold the model's push while the clip is past the bottom (`bottomY`, AppKit's last origin),
    /// the model's target is the bottom or past it, and the person's scroll runs or its settle does (a wheel
    /// event of theirs is still current, made within `bottomSettleWindow`).
    static func holdsBottomSettle(clipY: CGFloat, target: CGFloat, bottomY: CGFloat, live: Bool, wheelAge: TimeInterval?) -> Bool {
        guard clipY > bottomY + 0.5, target >= bottomY - 0.5 else { return false }
        if live { return true }
        guard let wheelAge else { return false }
        return wheelAge < bottomSettleWindow
    }

    /// Seconds after the person's last wheel event during which an overshoot past the bottom is their settle.
    static let bottomSettleWindow: TimeInterval = 1.5

    // MARK: Scroller

    /// The knob shows the position in the whole history (the loaded window
    /// is a few hundred messages of a million), as the window view's own
    /// thumb does.
    override func reflectScrolledClipView(_ cView: NSClipView) {
        super.reflectScrolledClipView(cView)
        guard let demo, let s = verticalScroller as? SequenceScroller else { return }
        s.place(demo.historyFraction, proportion: demo.historyProportion)
        // The indicator shows only while the person scrolls (wheel, trackpad, keys,
        // knob): Messages shows none at rest, on a pointer move, during live resize or
        // when the app moves the transcript (a send pinning it to the bottom).
        let y = cView.bounds.origin.y
        if y != lastRevealOrigin {
            if applyingModel == 0, !inLiveResize, !Self.isElasticSettle(cView) { s.reveal() }
            lastRevealOrigin = y
        }
    }
    /// An origin change in the elastic overshoot past either end that no finger or momentum
    /// phase drives: AppKit's rubber band for a line wheel at the end, or its settle back.
    /// Messages (UIKit) does not overshoot on a line wheel, so it neither shows the scroller
    /// for a wheel toward an end it is already at (scrollbar-hover +9.6 s) nor restarts the
    /// hold while the transcript settles (scrollbar-scroll-fade +3.9 s: its hold counts from
    /// the last move inside the range). The rubber band itself stays (native scrolling).
    private static func isElasticSettle(_ clip: NSClipView) -> Bool {
        let b = clip.bounds, d = clip.documentRect, i = clip.contentInsets
        guard b.minY < d.minY - i.top - 0.5 || b.maxY > d.maxY + i.bottom + 0.5 else { return false }
        if let e = NSApp.currentEvent, e.type == .scrollWheel,
           e.phase == .began || e.phase == .changed || e.momentumPhase == .began || e.momentumPhase == .changed { return false }
        return true
    }
    private var lastRevealOrigin: CGFloat = .nan

    /// The scroller's track spans window y `top` to `bottom` (points from the window's top):
    /// Messages' track runs from under the header (80) to the field's top edge
    /// (scrollbar-hover reference: 80 - 998.5 at a field top of 999). The insets are
    /// corrected by the measured slot (AppKit adds its own inset at each end).
    func placeScroller(top: CGFloat, bottom: CGFloat) {
        guard let s = verticalScroller, let host = superview, s.window != nil else { return }
        let slot = host.convert(s.convert(s.rect(for: .knobSlot), to: nil), from: nil)
        let flipped = host.isFlipped
        let slotTop = flipped ? slot.minY : host.bounds.height - slot.maxY
        let slotBottom = flipped ? slot.maxY : host.bounds.height - slot.minY
        let dt = slotTop - top, db = bottom - slotBottom
        guard abs(dt) > 0.01 || abs(db) > 0.01 else { return }
        var i = scrollerInsets
        i.top -= dt
        i.bottom -= db
        scrollerInsets = i
    }

    // MARK: Track-click page

    /// A track click pages one view (the visible height less 40 pt, as the Page keys do).
    /// Messages animates it (scrollbar-track-click-take2): rows and thumb slide over 0.21 s
    /// with an ease-in-out curve (`scroll.page` in springs.json). Here the offset jumps at
    /// once, so the click's commit already lays out the landing view (no layout or page load
    /// in the frames of the motion), and one render-server animation on the transcript layer
    /// (`addPageMotion`) and one on the drawn thumb (`slideKnob`) show the slide. A second
    /// click while one runs adds its page to the landing offset and restarts the slide from
    /// where the rows and the thumb show, with a fresh `scroll.page` to the new end (Messages:
    /// scrollbar-track-chain-take1, two clicks 85 ms apart, fits this at 0.9 pt rms against
    /// 2.1 pt for two motions that add up; `--page-chain-additive` keeps the old rule). A
    /// wheel or trackpad scroll, or a knob press, stops the slide where it shows (`stopPage`).
    static let chainAdditive = ProcessInfo.processInfo.arguments.contains("--page-chain-additive")
    func page(_ dir: Int, event: NSEvent?) {
        guard let demo else { return }
        endPace()
        appMove += 1
        defer { appMove -= 1 }
        let el = Springs.element("scroll.page")
        let begin = Animate.now(demo.layer) - SequenceScroller.sinceInput(event)
        let from = clip.bounds.origin
        var to = from
        to.y += CGFloat(dir) * max(40, clip.bounds.height - 40)
        to = clip.constrainBoundsRect(NSRect(origin: to, size: clip.bounds.size)).origin
        let s = window?.backingScaleFactor ?? 2
        to.y = (to.y * s).rounded() / s
        guard abs(to.y - from.y) > 0.01 else { return }
        let scroller = verticalScroller as? SequenceScroller
        let bar = scroller?.barRect
        CATransaction.begin()
        // When the slide ends (event-driven: its animations completed or a scroll removed them),
        // the selection highlight drops the rows that only the slide showed.
        CATransaction.setCompletionBlock { [weak self] in
            if let sel = self?.document.controller?.selection, sel.showsHighlight { sel.refresh() }
        }
        // A chained click: the running slide stops where it shows (rows and thumb), and one new
        // slide goes from there to the new end.
        var shown = from.y
        var barFrom = bar
        if !Self.chainAdditive, demo.hasPageMotion {
            shown -= demo.cancelPageMotions(at: begin)
            if let top = scroller?.takeSlide(), var b = barFrom {
                let s = window?.backingScaleFactor ?? 2
                b.origin.y = (top * s).rounded() / s
                barFrom = b
            }
        }
        // The motion first: the jump's layout pass keeps the rows it starts from (overscan).
        demo.addPageMotion(to.y - shown, el, begin: begin)
        clip.scroll(to: to)
        reflectScrolledClipView(clip)
        // The list rounds to its own grid: the motion covers what the offset really moved.
        let moved = clip.bounds.origin.y - from.y
        if abs(moved - (to.y - from.y)) > 0.01 { demo.addPageMotion(moved - (to.y - from.y), el, begin: begin) }
        if let scroller, let barFrom { scroller.slideKnob(from: barFrom, el, begin: begin) }
        CATransaction.commit()
        prerenderPage(beyond: dir)
        watchPageInput()
    }

    /// The pointer entered the scroller strip (a track click may follow): cells for eight viewports
    /// of rows (three chained clicks keep about four on screen, the pool keeps the rest for the
    /// next click before the motions end) and the bitmaps of one page above and below, made now,
    /// a batch per run-loop pass and off main, not in the click's frames.
    func preparePaging() {
        demo?.reservePageCells(screens: 8)
        prerenderPage(beyond: -1)
        prerenderPage(beyond: 1)
    }

    /// The next page in the direction of the move gets its row bitmaps off main now: the rows a
    /// following click (or a scroll) shows first are ready when it comes.
    private func prerenderPage(beyond dir: Int) {
        guard RowBitmaps.prerenderEnabled, let r = collection as? RowRecycler else { return }
        PaletteScope.with(PaletteScope.palette(of: r)) { prerenderPage(r, beyond: dir) } // cmux: in its view's palette
    }
    private func prerenderPage(_ r: RowRecycler, beyond dir: Int) {
        let b = r.bounds, h = b.height
        let rect = dir > 0 ? CGRect(x: b.minX, y: b.maxY, width: b.width, height: h) : CGRect(x: b.minX, y: b.minY - h, width: b.width, height: h)
        let n = r.layout.model.count
        for a in r.layout.layoutAttributesForElements(in: rect) ?? [] where a.indexPath.item < n {
            guard let spec = r.layout.model.rows[checked: a.indexPath.item]?.spec else { continue } // checked
            switch spec.kind { case .receipt, .typing: continue; default: break }
            if !RowBitmaps.shared.has(spec, scale: r.labRenderScale) { RowBitmaps.shared.request(spec, scale: r.labRenderScale) }
        }
    }

    private var pageInputMonitor: Any?
    /// While a page slides: a wheel or trackpad scroll in this window stops it first (a local
    /// monitor sees the event before the scroll view applies it). Removed when nothing slides.
    private func watchPageInput() {
        guard pageInputMonitor == nil else { return }
        pageInputMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            guard let self else { return e }
            if e.window === self.window { self.stopPage() }
            return e
        }
    }
    /// Stops a sliding page where it shows: the offset takes the presented translation and the
    /// motions go, in one transaction (no frame shows a jump). Also the end of the input watch.
    /// `at`: the layer time to stop at (bench; default now).
    func stopPage(at time: CFTimeInterval? = nil) {
        if let m = pageInputMonitor { NSEvent.removeMonitor(m); pageInputMonitor = nil }
        guard let demo, demo.hasPageMotion else { demo?.cancelPageMotions(); return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let scroller = verticalScroller as? SequenceScroller
        let thumbShown = scroller?.presentedBarTop
        let rest = demo.cancelPageMotions(at: time)
        if abs(rest) > 0.01, let cv = collection {
            // On the device-pixel grid, as the list keeps it (at most half a pixel from where it showed).
            let s = window?.backingScaleFactor ?? 2
            scroll(toModelOffset: ((cv.contentOffset.y - rest) * s).rounded() / s)
        }
        if let scroller, let thumbShown { scroller.stopSlide(shownTop: thumbShown) }
        CATransaction.commit()
    }

    /// Scroll to a shared offset through the clip view (bench, audit, keys).
    func scroll(toModelOffset y: CGFloat) {
        endPace()
        appMove += 1
        defer { appMove -= 1 }
        clip.scroll(to: NSPoint(x: 0, y: y + shift))
        reflectScrolledClipView(clip)
    }

    /// AppKit changed the automatic insets (titlebar, accessory): the
    /// document's top follows.
    private var tiling = false
    /// Layout sets the automatic insets (titlebar adjacency), which scrolls
    /// the clip view: the model offset wins there too.
    override func layout() {
        applyingModel += 1
        super.layout()
        applyingModel -= 1
        if !tiling { tiling = true; syncFromModel(); tiling = false }
    }

    /// cmux: runs `change`, a geometry change of the host (Home's zoom: its bounds scale), as the model's. AppKit
    /// realigns the clip view to the new pixel grid inside it, and a realignment is not the reader's scroll: in a
    /// window shrunk on screen it met a clip held 13.5 pt short of the bottom by the document's old end, and
    /// clipMoved unpinned the chat, so no send or reply followed again (first-run audit row 8, cmux-shots/first-run
    /// at 4:49). The model's offset is placed again after it, as after layout() and tile().
    func placing(_ change: () -> Void) {
        applyingModel += 1
        change()
        applyingModel -= 1
        syncFromModel()
    }

    override func tile() {
        // AppKit keeps the visible content in place when the automatic inset
        // changes (it moves the clip view); the shared model's offset (pinned
        // or anchored) wins instead.
        applyingModel += 1
        super.tile()
        applyingModel -= 1
        guard !tiling else { return }
        tiling = true
        syncFromModel()
        tiling = false
    }
}

/// The scroll trace's scroll view. With responsive scrolling AppKit reads a
/// trackpad gesture from the window server's stream on its own thread, so
/// events a probe posts into the app's queue never move it (measured: wheel
/// clicks scroll, phased trackpad events do not). Overriding `scrollWheel(_:)`
/// opts a scroll view out of responsive scrolling: AppKit then applies the
/// posted stream (phases, momentum, elasticity) on the main thread. Used only
/// with `--scroll-trace`; the app keeps responsive scrolling.
final class TraceableTranscriptScrollView: TranscriptScrollView {
    override func scrollWheel(with event: NSEvent) { super.scrollWheel(with: event) }
}

/// Flipped clip view (the transcript's content coordinates are y-down).
final class TranscriptClipView: NSClipView {
    override var isFlipped: Bool { true }
}

/// The scroll view's document: no drawing, no layers of its own (the rows are
/// the shared layer tree's). It forwards clicks, menus and drops to the
/// controller in window-content coordinates.
final class TranscriptDocumentView: NSView {
    weak var controller: ChatController?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {}
    /// First responder only while it holds a text selection (Copy); a click
    /// leaves the compose field focused.
    override var acceptsFirstResponder: Bool { takesFocus || (controller.map { $0.selection.dragging || !$0.selection.isEmpty } ?? false) }
    /// Set around a click in the transcript: Messages takes the focus from the field then.
    var takesFocus = false
    /// Typing while the transcript has the focus goes to the field.
    override func keyDown(with event: NSEvent) {
        guard let c = controller, let chars = event.characters, !chars.isEmpty,
              event.modifierFlags.intersection([.command, .control]).isEmpty,
              chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { super.keyDown(with: event); return }
        c.focusCompose()
        window?.firstResponder?.keyDown(with: event)
    }
    private func hostPoint(_ e: NSEvent) -> CGPoint { controller?.host.convert(e.locationInWindow, from: nil) ?? .zero }
    override func mouseDown(with event: NSEvent) {
        PaletteScope.claimProcess(PaletteScope.palette(of: self)) // cmux: the chat clicked in gives the process palette
        controller?.mouseDown(at: hostPoint(event), event)
    }
    override func mouseDragged(with event: NSEvent) { controller?.mouseDragged(at: hostPoint(event), event) }
    override func mouseUp(with event: NSEvent) { controller?.mouseUp(at: hostPoint(event), event) }
    override func menu(for event: NSEvent) -> NSMenu? { NSMenu.systemFree(controller?.menu(at: hostPoint(event))) }
}

/// The overlay scroller over a paged history: knob position and length come
/// from the window view (message sequence over the history), not from the
/// loaded document's extent. Dragging the knob jumps to that place in history.
final class SequenceScroller: NSScroller {
    private var fixed: (value: Double, proportion: CGFloat)?
    var onJump: (Double) -> Void = { _ in }
    /// A track click with "click in the scroll bar: jump to the next page" (+1 down, -1 up).
    var onPage: (Int) -> Void = { _ in }
    /// While the person drags the knob it stays under the pointer: model updates
    /// (estimates resolving, pages loading) wait and apply on release.
    private(set) var dragging = false
    private var pendingModel: (Double, CGFloat)?
    func place(_ value: Double, proportion: CGFloat) {
        if dragging { pendingModel = (value, proportion); return }
        fixed = (value, proportion)
        if doubleValue != value { super.doubleValue = value }
        if knobProportion != proportion { super.knobProportion = proportion }
    }
    override var doubleValue: Double {
        get { super.doubleValue }
        set { super.doubleValue = fixed?.value ?? newValue }
    }
    override var knobProportion: CGFloat {
        get { super.knobProportion }
        set { super.knobProportion = fixed?.proportion ?? newValue }
    }
    /// cmux: AppKit's arrow and page parts of this scroller are buttons with only a subrole, which
    /// an accessibility client that reads names meets as unnamed controls (goal a11y-baseline:
    /// the four after Home's Unread Messages filter). Named here; a part reads its attributes
    /// through these children, so a read while naming gets them unnamed instead of recursing.
    private var namingParts = false
    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren()
        guard !namingParts else { return children }
        namingParts = true
        defer { namingParts = false }
        for case let part as any NSAccessibilityProtocol in children ?? [] where part.accessibilityRole() == .button {
            guard (part.accessibilityLabel() ?? "").isEmpty, let subrole = part.accessibilitySubrole() else { continue }
            let name: String? = switch subrole {
            case .incrementPage: CmuxStrings.scrollerPageDown
            case .decrementPage: CmuxStrings.scrollerPageUp
            case .incrementArrow: CmuxStrings.scrollerScrollDown
            case .decrementArrow: CmuxStrings.scrollerScrollUp
            default: nil
            }
            if let name { part.setAccessibilityLabel(name) }
        }
        return children
    }
    /// AppKit invalidates its own knob rect when the value changes; the drawn bar sits up to
    /// `knobBottomInset` (plus pixel rounding) above it and spans the expanded width, so every
    /// invalidation covers the scroller's full width and 2 pt more at each end. (Without it a
    /// slow knob drag left the bar's old top rows in the track: horizontal streaks above the
    /// thumb in ours-scrollbar-drag-slow-take84, the row's transcript excess 4.7.)
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        guard !invalidRect.isEmpty else { return super.setNeedsDisplay(invalidRect) }
        super.setNeedsDisplay(NSRect(x: bounds.minX, y: invalidRect.minY - 2, width: bounds.width, height: invalidRect.height + 4))
    }
    /// Messages' scroll indicator, macOS 27 (lossless scrollbar-* references, right 20 pt strip):
    /// - at rest with overlay scrollers (Show scroll bars: Automatic with a trackpad, or When
    ///   scrolling): hidden; with legacy scrollers (Always, or Automatic with a mouse): shown.
    /// - scrolling: a 7 pt thumb (window x 619-626), white at 0.502 (143 over the background 30),
    ///   a 0.5 pt black edge at 0.2 (24), capsule ends on whole device pixels; no track.
    /// - pointer in the scroller strip while the thumb shows: at once an 11 pt thumb (615-626,
    ///   the same white, 156 over the track) and a full-height track, white at 0.1156 (56 over
    ///   30; the window's edge column 53 -> 76 under it), from x 612 to the window edge, with a
    ///   faint left rim (70, 61 at 612 and 612.5).
    /// - fades: wheel reveal 0.24 s cubic-bezier (0.3, 1, 0.6, 1); after the last wheel event
    ///   0.72 s, then 0.125 s linear; after the pointer leaves the strip 0.80 s, then 0.22 s
    ///   cubic-bezier (0.294, 0.493, 0.389, 0.946) (scrollbar-hover, rms 0.003).
    /// - a press while hidden goes to the transcript (scrollbar-hidden-press).
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        guard shown, expanded, window != nil else { return }
        let right = barRight
        let slot = rect(for: .knobSlot)
        let track = NSRect(x: right - 14, y: slot.minY, width: bounds.maxX - (right - 14), height: slot.height)
        NSColor(white: 1, alpha: 0.1156).setFill()
        track.fill()
        NSColor(white: 1, alpha: 0.07).setFill()
        NSRect(x: track.minX, y: track.minY, width: 0.5, height: track.height).fill(using: .sourceOver)
        NSColor(white: 1, alpha: 0.025).setFill()
        NSRect(x: track.minX + 0.5, y: track.minY, width: 0.5, height: track.height).fill(using: .sourceOver)
    }
    private(set) var shown = false
    /// Pointer in the scroller strip while the thumb shows (wide thumb and track).
    private(set) var expanded = false
    private var pointerInside = false
    private var hideTimer: Timer?, showTimer: Timer?
    static let showDelay: TimeInterval = 0, fadeInTime: TimeInterval = 0.24
    /// Our own delay from a main-thread timer firing to the first changed frame on screen (the
    /// timer's run-loop turn, the commit, one render frame): 2 frames at 120 Hz, measured on the
    /// lossless strip takes. Only the widening (drawn on main) still uses a timer; the fades are
    /// render-server animations that begin at the input's time plus the hold (scheduleHide).
    static let timerToScreen: TimeInterval = 2.0 / 120
    /// Time since the input event was made (its timestamp), so a hold counts from the input,
    /// not from when the event reached this view (0 without an event; at most 0.1 s).
    static func sinceInput(_ e: NSEvent?) -> TimeInterval {
        guard let e, e.timestamp > 0 else { return 0 }
        return min(0.1, max(0, ProcessInfo.processInfo.systemUptime - e.timestamp))
    }
    /// Messages' visual holds (lossless strips): 0.72 s after the last wheel event, 0.78 s
    /// after the pointer leaves the strip, 0.53 s after a drag's release outside it.
    /// The wheel fade-out: 0.125 s linear (120 Hz strip takes, drain window 2026-10-09 20:56:
    /// 0.092 s showed 41-50 ms against real Messages' 58-67 ms; scaled by the mean, 62.5 / 45.5).
    static let holdTime: TimeInterval = 0.72, fadeTime: TimeInterval = 0.125
    /// The leave hold counts from the pointer's exit from the strip (scrollbar-hover: exit at
    /// +7.1425 s, fade from +7.917-7.925 s: 0.775-0.783 s; 0.80 was measured from the 'leave' mark).
    static let leaveHold: TimeInterval = 0.78, leaveFade: TimeInterval = 0.22
    static let dragReleaseHold: TimeInterval = 0.53
    /// Legacy scrollers (the system setting): always shown, never faded.
    var legacy: Bool { NSScroller.preferredScrollerStyle == .legacy }
    private var styleObserver: NSObjectProtocol?
    private var wheelMonitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, let m = wheelMonitor { NSEvent.removeMonitor(m); wheelMonitor = nil }
        if window != nil, wheelMonitor == nil {
            // A local monitor sees each wheel event without opting the scroll view out of
            // responsive scrolling (a scrollWheel(_:) override would).
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                self?.wheelSeen(e)
                return e
            }
        }
        if styleObserver == nil {
            styleObserver = NotificationCenter.default.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.applyStyle()
            }
        }
        applyStyle()
    }
    private func applyStyle() {
        cancelHide(); showTimer?.invalidate()
        if legacy { shown = true; alphaValue = 1 } else if !dragging && !pointerInside { shown = false; expanded = false; alphaValue = 0 }
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // The strip only (no wake-ups for pointer moves elsewhere in the window).
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    /// Messages widens the thumb 0.075 s after the pointer enters the strip (four lossless
    /// takes: 0.074-0.083 s from the entry to the first wide frame), less our timer-to-screen delay.
    static let expandDelay: TimeInterval = 0.075 - timerToScreen
    private var expandTimer: Timer?
    override func mouseEntered(with event: NSEvent) {
        pointerInside = true
        guard shown else { return }
        (superview as? TranscriptScrollView)?.preparePaging()
        cancelHide()
        if !legacy, alphaValue < 1, showTimer?.isValid != true { alphaValue = 1 }
        guard !expanded else { return }
        expandTimer?.invalidate()
        expandTimer = Timer.scheduledTimer(withTimeInterval: Self.expandDelay, repeats: false) { [weak self] _ in
            guard let self, self.pointerInside || self.dragging, self.shown else { return }
            self.expanded = true
            self.needsDisplay = true
        }
    }
    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        if !expanded { expandTimer?.invalidate() }
        guard shown, !dragging else { return }
        scheduleHide(after: Self.leaveHold - Self.sinceInput(event), fade: Self.leaveFade, curve: CAMediaTimingFunction(controlPoints: 0.294, 0.493, 0.389, 0.946))
    }
    /// A press where nothing shows goes to the transcript under it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        shown ? super.hitTest(point) : nil
    }
    func reveal() {
        if legacy { return }
        cancelHide()
        if !shown {
            shown = true
            alphaValue = 0
            needsDisplay = true
            showTimer?.invalidate()
            showTimer = Timer.scheduledTimer(withTimeInterval: Self.showDelay, repeats: false) { [weak self] _ in
                guard let self, self.shown else { return }
                NSAnimationContext.runAnimationGroup { c in
                    c.duration = Self.fadeInTime
                    c.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 1, 0.6, 1)
                    self.animator().alphaValue = 1
                }
            }
        } else if showTimer?.isValid != true, alphaValue < 1 {
            // Scrolling again during the fade-out: back to full at once.
            alphaValue = 1
        }
        // The pointer resting in the strip keeps it (it fades after leaving).
        guard !pointerInside else { return }
        let e = NSApp.currentEvent.flatMap { $0.type == .scrollWheel ? $0 : nil }
        scheduleHide(after: Self.holdTime - Self.sinceInput(e), fade: Self.fadeTime, curve: CAMediaTimingFunction(name: .linear))
    }
    /// Every wheel event over the transcript restarts a pending hold, also one that moves
    /// nothing (at an end): Messages holds 0.72 s from its LAST wheel event though its
    /// transcript stopped 0.14 s before it (scrollbar-scroll-fade, mark back). A wheel that
    /// moves nothing does not show a hidden scroller (scrollbar-hover +9.6 s).
    private func wheelSeen(_ e: NSEvent) {
        guard hideTimer?.isValid == true, !pointerInside, !dragging, !legacy, e.window === window,
              let sv = superview as? NSScrollView, sv.bounds.contains(sv.convert(e.locationInWindow, from: nil)) else { return }
        scheduleHide(after: Self.holdTime - Self.sinceInput(e), fade: Self.fadeTime, curve: CAMediaTimingFunction(name: .linear))
    }
    private static let hideKey = "messageslab.scroller.hide"
    /// Stops a pending or running fade: the model alpha is still 1, so the thumb is full again.
    private func cancelHide() {
        hideTimer?.invalidate()
        layer?.removeAnimation(forKey: Self.hideKey)
    }
    /// The fade is a render-server animation that begins `hold` from now (the callers pass the
    /// hold less the input event's age), so it starts on the frame Messages' does, with no
    /// run-loop or commit delay and no main-thread frames (a main-thread fade repeated frames).
    /// A timer at its end sets the model state.
    private func scheduleHide(after hold: TimeInterval, fade: TimeInterval, curve: CAMediaTimingFunction) {
        cancelHide()
        guard !dragging, !pointerInside, !legacy else { return }
        if let layer {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1; a.toValue = 0
            a.beginTime = layer.convertTime(CACurrentMediaTime() + max(0, hold), from: nil)
            a.duration = fade
            a.timingFunction = curve
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            layer.add(a, forKey: Self.hideKey)
        }
        hideTimer = Timer.scheduledTimer(withTimeInterval: max(0, hold) + fade, repeats: false) { [weak self] _ in
            guard let self, !self.dragging, !self.pointerInside, !self.legacy else { self?.cancelHide(); return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.alphaValue = 0
            self.layer?.removeAnimation(forKey: Self.hideKey)
            CATransaction.commit()
            self.shown = false
            self.expanded = false
            self.needsDisplay = true
        }
    }
    /// The thumb's right edge (scroller coordinates): the window's right edge minus 2 pt.
    /// The scroller's own right edge: in a cmux-next Home pane the window's right edge is not
    /// the transcript's (the same place when the pane is the window).
    private var barRight: CGFloat { bounds.maxX - 2 }
    /// The drawn bar (scroller coordinates): 7 pt (11 pt expanded) wide, right edge at the
    /// window's right edge minus 2 pt, top and bottom on whole device pixels at every
    /// position (no row of the edge lost or doubled while it moves).
    /// Messages' thumb stops 1.5 pt above its track's end at the bottom (65 pt thumb at 932-997,
    /// track to 998.5: scrollbar-drag-* and -hover at rest) and reaches the track's top; AppKit's
    /// knob ends at the slot's end. The drawn bar travels over the slot less this inset.
    static let knobBottomInset: CGFloat = 1.5
    var barRect: NSRect {
        guard let win = window else { return .zero }
        let k = rect(for: .knob), slot = rect(for: .knobSlot)
        let s = win.backingScaleFactor
        let travel = slot.height - k.height
        let y = travel > 0 ? slot.minY + (k.minY - slot.minY) * (travel - Self.knobBottomInset) / travel : k.minY
        let top = (y * s).rounded() / s, h = max(1, (k.height * s).rounded() / s)
        let w: CGFloat = expanded ? 11 : 7
        return NSRect(x: barRight - w, y: top, width: w, height: h)
    }
    override func drawKnob() {
        guard shown else { slide?.isHidden = true; return }
        if slide != nil { placeSlide(); return }
        drawBar(barRect)
    }

    // MARK: Page slide

    /// While a track click's page slides, the drawn bar is a view of its own (the same drawing) at
    /// the model position, with an additive render-server animation from where the bar was: the
    /// track stays in the scroller's drawing, only the bar moves. At the end the scroller draws it
    /// again and the view goes, in one transaction.
    private final class SlideBar: NSView {
        weak var scroller: SequenceScroller?
        var yDown = true
        override var isFlipped: Bool { yDown }
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) { scroller?.drawBar(bounds.insetBy(dx: 1, dy: 1)) }
    }
    private var slide: SlideBar?
    private var slideGeneration = 0
    private var slideKeys: [String] = []
    /// The live slides (view points the bar starts away from the model bar, timing, begin): the
    /// bar's shown place in closed form (no presentation layer: a stop reads it in its own commit).
    private var slideMotions: [(CGFloat, SpringElement, CFTimeInterval)] = []
    func slideKnob(from old: NSRect, _ el: SpringElement, begin: CFTimeInterval) {
        guard shown, window != nil else { return }
        let bar = barRect
        guard abs(old.minY - bar.minY) > 0.01 else { return }
        if slide == nil {
            let v = SlideBar(frame: bar.insetBy(dx: -1, dy: -1))
            v.scroller = self
            v.yDown = isFlipped
            v.wantsLayer = true
            v.layerContentsRedrawPolicy = .onSetNeedsDisplay
            addSubview(v)
            slide = v
            needsDisplay = true   // the bar leaves the scroller's own drawing
        }
        guard let v = slide, let l = v.layer else { return }
        // Where AppKit puts the layer for the old and the new bar (no assumption about the flip).
        v.setFrameOrigin(old.insetBy(dx: -1, dy: -1).origin)
        let from = l.position.y
        placeSlide()
        let to = l.position.y
        slideGeneration += 1
        let gen = slideGeneration
        // Ends when this animation ends, unless a later click added one (its own end then).
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.slideGeneration == gen else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.endSlide()
            CATransaction.commit()
        }
        slideKeys += Animate.scalar(l, "position.y", from: Double(from), to: Double(to), el, begin: begin)
        slideMotions.append((old.minY - bar.minY, el, begin))
        CATransaction.commit()
    }
    /// The drawn bar's top as it shows now (bench: the slide's presented layer while it slides).
    var presentedBarTop: CGFloat {
        guard slide != nil, let l = layer else { return barRect.minY }
        let now = Animate.now(l)
        return barRect.minY + slideMotions.reduce(0) { $0 + $1.0 * CGFloat(1 - $1.1.value(now - $1.2, from: 0, to: 1)) }
    }
    /// The slide's view follows the model bar (a value or width change while it slides).
    private func placeSlide() {
        guard let v = slide else { return }
        v.isHidden = false
        let f = barRect.insetBy(dx: -1, dy: -1)
        if v.frame.size != f.size { v.setFrameSize(f.size); v.needsDisplay = true }
        if v.frame.origin != f.origin { v.setFrameOrigin(f.origin) }
    }
    /// A chained track click restarts the slide: the bar's running animations go (the slide view
    /// stays) and the next `slideKnob` starts from where the bar shows now, which this returns.
    func takeSlide() -> CGFloat? {
        guard let v = slide, !slideMotions.isEmpty else { return nil }
        let top = presentedBarTop
        slideKeys.forEach { v.layer?.removeAnimation(forKey: $0) }
        slideKeys = []
        slideMotions = []
        return top
    }
    /// A scroll stopped the page: the bar leaves where it shows (`shownTop`) for the bar of the
    /// offset where the rows stopped. The thumb follows the message sequence, not the points, so
    /// the two differ by a few points mid-slide; a short ease-out covers that instead of a jump.
    func stopSlide(shownTop: CGFloat) {
        guard let v = slide else { return }
        slideKeys.forEach { v.layer?.removeAnimation(forKey: $0) }
        slideKeys = []
        slideMotions = []
        let bar = barRect
        guard abs(shownTop - bar.minY) >= 0.25, let s = window?.backingScaleFactor else { endSlide(); return }
        var from = bar
        from.origin.y = (shownTop * s).rounded() / s
        guard let clockLayer = layer ?? v.layer else { endSlide(); return } // no force unwrap
        slideKnob(from: from, Self.slideStop, begin: Animate.now(clockLayer))
        if slideKeys.isEmpty { endSlide() }
    }
    /// The stop's ease-out (not measured: Messages' stop of a sliding page has no reference take).
    static let slideStop = SpringElement(name: "scroller.slideStop", from: 0, to: 1, components: [
        .init(delay: 0, spring: Spring(duration: 0.12, bounce: 0), delta: 1, curve: Curve(x1: 0, y1: 0, x2: 0.58, y2: 1, duration: 0.12))])
    /// The bar is drawn by the scroller again (now, in this transaction) and the slide view goes.
    func endSlide() {
        guard let v = slide else { return }
        slideKeys.forEach { v.layer?.removeAnimation(forKey: $0) }
        slideKeys = []
        slideMotions = []
        slide = nil
        slideGeneration += 1
        needsDisplay = true
        displayIfNeeded()
        v.removeFromSuperview()
    }

    fileprivate func drawBar(_ bar: NSRect) {
        let r = bar.width / 2
        NSColor(white: 0, alpha: 0.2).setFill()
        let edge = NSBezierPath(roundedRect: bar.insetBy(dx: -0.5, dy: -0.5), xRadius: r + 0.5, yRadius: r + 0.5)
        edge.append(NSBezierPath(roundedRect: bar, xRadius: r, yRadius: r).reversed)
        edge.fill()
        NSColor(white: 1, alpha: 0.5022).setFill()
        NSBezierPath(roundedRect: bar, xRadius: r, yRadius: r).fill()
    }

    // MARK: Pointer

    /// Knob or track. On the knob: drag. In the track: the system's "Click in the
    /// scroll bar" setting (AppleScrollerPagingBehavior): jump to the spot (then
    /// drag from the knob's middle), or page toward the click.
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let knob = rect(for: .knob)
        let jump = UserDefaults.standard.bool(forKey: "AppleScrollerPagingBehavior") != event.modifierFlags.contains(.option)
        let onKnob = knob.insetBy(dx: -4, dy: 0).contains(p) || !rect(for: .knobSlot).contains(p) && knob.minY <= p.y && p.y <= knob.maxY
        // A knob press or a jump stops a sliding page where it shows (the knob is then where it is drawn).
        if onKnob || jump, slide != nil, let sv = superview as? TranscriptScrollView {
            sv.stopPage()
            return mouseDown(with: event)
        }
        if onKnob {
            track(event, grab: p.y - knob.minY); return
        }
        if jump {
            dragBegan(at: p.y, grab: knob.height / 2)
            dragMoved(to: p.y)
            track(nil, grab: knob.height / 2)
        } else {
            reveal()
            onPage(p.y > knob.midY ? 1 : -1)
        }
    }
    override func trackKnob(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        track(event, grab: p.y - rect(for: .knob).minY)
    }
    private func track(_ first: NSEvent?, grab: CGFloat) {
        if let first { dragBegan(at: convert(first.locationInWindow, from: nil).y, grab: grab) }
        while let ev = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if ev.type == .leftMouseUp { break }
            dragMoved(to: convert(ev.locationInWindow, from: nil).y)
        }
        dragEnded()
    }

    // Drag steps (also driven directly by the self-test).
    private var grab: CGFloat = 0
    private var dragProportion: CGFloat = 0
    /// The knob drag began (true) or ended (false).
    var onDrag: (Bool) -> Void = { _ in }
    func dragBegan(at y: CGFloat, grab g: CGFloat) {
        dragging = true; grab = g; dragProportion = knobProportion
        onDrag(true)
        reveal()
    }
    /// The knob's top goes to the pointer minus the grab offset (clamped at the ends);
    /// its size stays as it was when the drag began.
    func dragMoved(to y: CGFloat) {
        let slot = rect(for: .knobSlot)
        let kh = rect(for: .knob).height
        let v = Double(max(0, min(1, (y - grab - slot.minY) / max(1, slot.height - kh))))
        fixed = (v, dragProportion)
        super.doubleValue = v
        onJump(v)
    }
    func dragEnded() {
        dragging = false
        onDrag(false)
        if let (v, prop) = pendingModel { pendingModel = nil; place(v, proportion: prop) }
        // The drag's event loop takes the pointer's exit: read where it is now.
        if let w = window { pointerInside = bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) }
        reveal()
        if !pointerInside && expanded {
            // Released outside the strip: Messages holds 0.53 s after the release, then
            // the same 0.22 s fade (scrollbar-drag-fast and -slow, both ended below the track).
            scheduleHide(after: Self.dragReleaseHold - Self.sinceInput(NSApp.currentEvent), fade: Self.leaveFade, curve: CAMediaTimingFunction(controlPoints: 0.294, 0.493, 0.389, 0.946))
        }
    }
}

/// The shim's `UIScrollView.physics`: in this app only the tracking flags,
/// set by the NSScrollView during a live scroll (AppKit does the physics).
final class ScrollPhysics {
    unowned let view: UIScrollView
    var isTracking = false
    var isDragging = false
    var isDecelerating = false
    init(_ v: UIScrollView) { view = v }
}

public import AppKit
public import CmuxNextSettings
import CmuxNextWakeups
import os

/// The size of the frame a page shows now (``PageWebView/drawn``).
///
/// WebKit shows a view's last presented frame until its web process lays the document out again. A page that drew at
/// one size and shows at another (Settings kept after its tab closed and opened again in a narrower pane, the pool's
/// spare parked at another size than its pane) shows the old layout, cut off or pushed aside, for as long as that takes.
/// Aziz, 2026-12-07: Settings opened with its detail column 584 pt too far right for 5 refreshes, and for 2 on the
/// reopen ("there must be no incomprehensible state"). `hasPainted` says only that the document painted once. A host
/// about to show a page asks here whether the frame the page holds was laid out for the size it gets there
/// (``has(_:)``), and keeps what it showed until it was (``when(_:)``).
///
/// The size is known only from a frame the page presented at it (``PageWebView/afterFrame(at:_:)``): after the
/// document's first paint, and after a new size stayed for ``settle``, so a resize's frames ask nothing. It stays
/// known while the page cannot draw (hidden, or out of its window): WebKit keeps that frame, and a hidden page
/// resized with its pane still holds the frame of its old size. A new document or a pool claim forgets it.
///
/// A tracked page also counts as painted only with such a frame. The paint probe waits for one animation frame, not
/// for the viewport or for the window to present it, so a claimed spare could report while it still showed its parked
/// size's layout (``confirmPaint()``); and a page put where it shows holding another size's frame has its paint taken
/// back (``redrawIfStale()``). A pane's paint hold then keeps what it showed until the frame exists, as it does for a
/// page that never painted. Each such wait is kept and logged (``lastArrival``).
///
/// A kept page's first return to a window owes its frame too, at the size it drew at (``returns()``): WebKit shows
/// that view empty until the web process drew again.
///
/// A page nobody asks about does none of this (``tracks``): no timer, no call into the page.
@MainActor
public final class PageDrawnSize {
    /// How long a new size stays before the page is asked for a frame at it.
    public static let settle: Duration = .milliseconds(100)
    /// How long a paint waits for its frame at most. A page whose answer never comes (its web process gone in the
    /// wait) counts as painted then, as every page did before it was tracked.
    public static let giveUp: Duration = .seconds(1)

    /// One wait for the frame at the page's size before the page counted as painted.
    public struct Arrival: Sendable, Equatable {
        /// `document`: a new document's or a claim's first paint. `resized`: the page was shown at another size than
        /// the frame it held. `route`: its host asked it for a route while nobody could see it (``routed()``).
        /// `returned`: a kept page's first return to a window, at the size of the frame it held (``returns()``).
        public enum Cause: String, Sendable { case document, resized, route, returned }
        public var cause: Cause
        /// The size the frame was laid out for.
        public var size: CGSize
        /// The size of the frame the page held until then (`resized`); nil when not known.
        public var held: CGSize?
        /// From the event that asked for the page (its key, click or menu pick; else from the moment its paint was
        /// cleared) to the frame.
        public var milliseconds: Double
        /// The frame never answered: the page counts as painted after ``PageDrawnSize/giveUp``, its size not known.
        public var gaveUp = false
    }

    /// The last ``Arrival``: how long whoever showed the page kept what it showed before (`debug.page`'s `drawn`).
    public private(set) var lastArrival: Arrival?

    /// The size, in points, the frame the page shows was laid out for; nil when not known.
    public private(set) var size: CGSize?
    /// Whether the page keeps ``size`` current. Its host sets it (a page tab: ``cameOnScreen(in:)``), and so does the
    /// first question (``has(_:)``, ``when(_:)``).
    public var tracks = false {
        didSet {
            guard tracks, !oldValue else { return }
            if owedSince == 0 { owedSince = Self.eventTime() }
            reconcile()
        }
    }

    private weak var page: PageWebView?
    /// The frame this waits for: one at a size that has to stay first, or one the page was asked for.
    private enum Wait {
        case settling(CGSize)
        case asked(CGSize)
    }
    private var wait: Wait?
    /// Each wait's number: a deadline or an answer of an older one is dropped.
    private var generation: UInt64 = 0
    private var waiters: [() -> Void] = []
    /// Set while the page's paint waits for a frame at its size, with why.
    private var owes: Arrival.Cause?
    /// When the wait began (system uptime), and the size of the frame held then.
    private var owedSince: TimeInterval = 0
    private var heldSize: CGSize?
    /// The page presented a frame in a window once, and came back into one since (``returns()``).
    private var presented = false
    private var cameBack = false
    /// Its first return's frame is owed: taken back once the page is in its place (``redrawIfStale()``).
    private var returnOwed = false
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "page")
    /// The clock ``settle`` runs on (tests end it at once); set before the first resize.
    var clock: any Clock<Duration> = ContinuousClock()
    private lazy var settleTimer = DemandTimer(owner: "page.drawn-size", clock: clock)
    /// In place of the page's frame wait: `swift test` windows get no compositor frames.
    var frameWait: (@MainActor (CGSize, @escaping @MainActor () -> Void) -> Void)?
    /// In place of the page's word that the route it was asked for is drawn (``routed()``), ahead of ``frameWait``.
    var routeWait: (@MainActor (@escaping @MainActor () -> Void) -> Void)?
    /// Asks the page (webviews/src/pages/shared/routeDrawn.ts); a page with no router to ask answers at once.
    static let routeDrawnScript = "const drawn = globalThis.__cmuxRouteDrawn; if (typeof drawn === \"function\") await drawn();"
    /// Waits for hidden-released transcript rows (`[data-rows-released]`) to restore via `MutationObserver`
    /// and the `cmux-transcript-rows-restored` event, keeping the deadline only as a bounded fallback.
    static let rowsRestoredScript = """
    if (document.querySelector("[data-rows-released]")) {
      await new Promise((done) => {
        let settled = false;
        const finish = () => {
          if (settled) return;
          settled = true;
          observer?.disconnect();
          removeEventListener("cmux-transcript-rows-restored", check);
          clearTimeout(deadline);
          done();
        };
        const check = () => { if (!document.querySelector("[data-rows-released]")) finish(); };
        const observer = document.documentElement ? new MutationObserver(check) : null;
        observer?.observe(document.documentElement, { subtree: true, childList: true, attributes: true, attributeFilter: ["data-rows-released"] });
        addEventListener("cmux-transcript-rows-restored", check);
        if (!document.querySelector("[data-rows-released]")) return finish();
        const deadline = setTimeout(finish, 400);
      });
    }
    """
    /// What the page runs before a frame wait (``PageWebView/afterFrame(at:_:)``): while a rerouted page's paint is
    /// owed, the question whether the route is drawn, so no frame of the route it showed before counts.
    var framePrelude: String { asksRoute ? Self.routeDrawnScript : "" }
    /// A page that has not painted was asked for a route where nobody sees it (``routed()``): the frame its first
    /// paint waits for asks the route first.
    private var routeOwed = false
    private var asksRoute: Bool { owes == .route || routeOwed }

    init(_ page: PageWebView) {
        self.page = page
    }

    /// Whether the frame the page shows was laid out for `size` (half a point of slack: a pane's frame on the pixel grid).
    public func has(_ size: CGSize) -> Bool {
        tracks = true
        return self.size.map { Self.same($0, size) } ?? false
    }

    /// Runs `body` once the page shows a frame laid out for the size it has: now when it does, else when the page, in a
    /// window and not hidden (a clear ancestor still draws), painted and presented one. A page closed first never runs it.
    public func when(_ body: @escaping () -> Void) {
        tracks = true
        if let size, let now = drawableSize, Self.same(size, now) { return body() }
        waiters.append(body)
        step(settled: true)
    }

    /// The page was laid out, came back on screen or entered a window: a size it has not drawn at is asked for once it
    /// stayed, or at once when someone waits to show the page.
    func reconcile() {
        step(settled: false)
    }

    /// The document painted its first frame: asked at once for one at the size it shows at.
    func painted() {
        routeOwed = false
        step(settled: true)
    }

    /// The document's paint probe reported. A tracked page that can draw where it is counts as painted
    /// (``PageWebView/notePainted()``) once it also presented a frame laid out for the size it has; any other page now.
    func confirmPaint() {
        guard let page else { return }
        guard tracks, !page.hasPainted, page.window != nil, !page.isHiddenOrHasHiddenAncestor,
              page.bounds.width >= 1, page.bounds.height >= 1 else { return page.notePainted() }
        owes = .document
        step(settled: true)
    }

    /// The page was put where it shows and has its size there. When the frame it holds was laid out for another size,
    /// its paint is taken back until it presented one at this size: its host keeps what it showed until then, where
    /// it would have shown the other size's layout (Settings' detail column 584 pt off, 2026-12-07).
    ///
    /// A Chromium page keeps its paint: under a hold's clear ancestor it is told hidden and presents no frame
    /// (``PageWebView/setChromiumVisibility(_:)``), so the wait would end only with the hold's limit.
    public func redrawIfStale() {
        tracks = true
        guard owes == nil, let page, !page.showsChromium, page.hasPainted, let now = drawableSize else { return }
        let returned = returnOwed
        returnOwed = false
        if !returned, let size, Self.same(size, now) { return }
        let held = size ?? heldSize
        page.paintedUptime = nil // forgets the size; the wait starts at the event that showed the page
        heldSize = held
        let sameSize = held.map { Self.same($0, now) } ?? false
        owes = returned && sameSize ? Arrival.Cause.returned : .resized
        step(settled: true)
    }

    /// Its keeper shows the page again, out of any window since its tab closed (Settings, kept between opens). The
    /// first time, the frame it holds is owed again even at the size it drew at: the kept Settings page came back
    /// EMPTY for 1 or 2 refreshes wherever no hold covered it (10 of 10 launches of a Release build, none of the 9
    /// later reopens; films 2026-12-08; 3 refreshes before the page was kept back for anything). Why only the first,
    /// as WebKit's source reads (not proved): it waits for the web process before it shows a view put back into a
    /// window only once it saw that view come back into one. ``redrawIfStale()`` takes the paint back once the page
    /// is in its place, and its pane keeps what it showed until the page presented a frame there (2 refreshes where
    /// a change of size already asked the same). A page that presented no frame yet has none to come back with, and
    /// one whose paint is owed already is kept back for that.
    func returns() {
        guard presented, !cameBack, let page else { return }
        cameBack = true
        returnOwed = page.hasPainted && !page.showsChromium
    }

    /// The same from a keeper in another module, with the route its host asks for now, if any
    /// (``PageWebView/reopen(route:)``): one call where it shows the page again.
    public func returns(at route: String?) {
        if let route { page?.reopen(route: route) }
        returns()
    }

    /// Its host asks the page for a route (``PageWebView/reopen(route:)``) while nobody can see it: kept out of its
    /// window after its tab closed, hidden, or where it waits for its next open (``KeptPage``, a
    /// ``PageOffscreenParking``). The frame it holds is the route it showed, and its router draws the
    /// new one only once that route's reads answered: shown at once, Settings opened on Appearance by a link showed
    /// General's rows under the new selection for six refreshes (film 2026-12-08). Its paint is taken back until the
    /// page said the route is drawn and presented a frame at its size, so its host keeps what it showed until then.
    /// A page on screen changes route in sight, as before. One that has not painted (made ahead of its first open
    /// and opened on a section) keeps its first paint owed as it is, and the frame that paint waits for asks the
    /// route first: its values were read for the section it was made on.
    func routed() {
        guard let page, !page.showsChromium,
              page.window == nil || page.isHiddenOrHasHiddenAncestor || page.superview is PageOffscreenParking else { return }
        guard page.hasPainted else {
            routeOwed = true
            return
        }
        tracks = true
        page.paintedUptime = nil // forgets the size; the wait starts at the event that asked for the route
        owes = .route
    }

    /// The view that hosts the page (a page tab's) came on screen: into a window, or unhidden, with the frame it has
    /// there. The page is tracked from here on, so a claimed page's paint waits for its frame (``confirmPaint()``); a
    /// painted one that holds another size's frame has its paint taken back (``redrawIfStale()``), and the pane that
    /// shows `host` keeps what it showed (its second look, once the view is in: `PaneContentView.show`). The page gets
    /// its size from `host`'s layout, run here.
    public func cameOnScreen(in host: NSView) {
        tracks = true
        guard let page, page.hasPainted, !page.showsChromium, host.window != nil, !host.isHiddenOrHasHiddenAncestor,
              host.bounds.width >= 1, host.bounds.height >= 1 else { return }
        host.layoutSubtreeIfNeeded()
        redrawIfStale()
    }

    /// A new document or a pool claim: what the page shows next is not what it drew.
    func forget() {
        generation &+= 1
        wait = nil
        size = nil
        heldSize = nil
        owes = nil
        routeOwed = false
        returnOwed = false // whatever cleared the paint keeps the page back
        owedSince = Self.eventTime()
        if tracks { settleTimer.cancel() }
    }

    /// `debug.page`'s `drawn`: the size known, whether a paint waits for its frame, and the last wait.
    public var debugValue: JSONValue {
        func text(_ size: CGSize?) -> JSONValue { size.map { JSONValue.string("\(Int($0.width))x\(Int($0.height))") } ?? .null }
        var members: [String: JSONValue] = ["tracks": .bool(tracks), "size": text(size)]
        members["waits"] = owes.map { JSONValue.string($0.rawValue) } ?? .null
        if let last = lastArrival {
            members["last"] = .object(["cause": .string(last.cause.rawValue), "size": text(last.size), "held": text(last.held),
                                       "ms": .number((last.milliseconds * 10).rounded() / 10), "gave_up": .bool(last.gaveUp)])
        }
        return .object(members)
    }

    /// The time (system uptime) of the event being handled when there is one, else now.
    private static func eventTime() -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        guard let event = NSApp?.currentEvent, now >= event.timestamp, now - event.timestamp < 0.25 else { return now }
        return event.timestamp
    }

    /// The page's size where it can draw a frame now: painted (or its paint waits for this frame), in a window, not
    /// hidden, not empty. Nil elsewhere.
    private var drawableSize: CGSize? {
        guard tracks, let page, page.hasPainted || owes != nil, page.window != nil, !page.isHiddenOrHasHiddenAncestor else { return nil }
        let size = page.bounds.size
        return size.width >= 1 && size.height >= 1 ? size : nil
    }

    private static func same(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) <= 0.5 && abs(a.height - b.height) <= 0.5
    }

    private func step(settled: Bool) {
        guard let now = drawableSize else { return }
        if let size, Self.same(size, now) { return answer() }
        // It draws at another size from here on: the frame it shows is not known until one at this size is presented.
        if let size { heldSize = size }
        size = nil
        if case let .asked(asked)? = wait, Self.same(asked, now) { return }
        if !settled, waiters.isEmpty, owes == nil { return waitToSettle(at: now) }
        settleTimer.cancel()
        generation &+= 1
        let generation = generation
        wait = .asked(now)
        if owes != nil { boundOwedWait(generation) }
        let done: @MainActor () -> Void = { [weak self] in self?.answered(now, generation) }
        // A rerouted page's frame counts only after the page drew the route: its frame wait asks that first (``framePrelude``).
        guard let frameWait else { page?.afterFrame(at: now) { done() }; return }
        let frame: @MainActor () -> Void = { [weak self] in if self?.generation == generation { frameWait(now, done) } }
        if asksRoute, let routeWait { routeWait(frame) } else { frame() }
    }

    /// Waits for `size` to stay before the page is asked. One deadline at a time: a resize's layouts, one a refresh,
    /// only note the latest size.
    private func waitToSettle(at size: CGSize) {
        wait = .settling(size)
        guard !settleTimer.isScheduled else { return }
        generation &+= 1
        let generation = generation
        settleTimer.schedule(after: Self.settle) { @MainActor [weak self] in
            // A reset between the deadline and this turn does not stop it (DemandTimer): the number does.
            guard let self, self.generation == generation, case let .settling(latest)? = self.wait else { return }
            self.wait = nil
            // Still changing when the deadline came: another round.
            self.step(settled: Self.same(latest, size))
        }
    }

    private func answered(_ asked: CGSize, _ generation: UInt64) {
        guard self.generation == generation else { return }
        wait = nil
        if owes != nil { settleTimer.cancel() } // its bound (``boundOwedWait(_:)``)
        // Hidden, out of its window or resized meanwhile: the answer says nothing about the frame it holds now.
        guard let now = drawableSize, Self.same(now, asked) else { return step(settled: false) }
        size = asked
        presented = true
        if let cause = owes, let page {
            arrived(Arrival(cause: cause, size: asked, held: heldSize, milliseconds: owedMilliseconds), at: page)
        }
        heldSize = nil
        answer()
    }

    /// A paint that waits for its frame waits ``giveUp`` at most (the settle timer is free while a paint is owed:
    /// that size is asked for at once). Hidden or out of its window by then, the page is asked again when it shows.
    private func boundOwedWait(_ generation: UInt64) {
        settleTimer.schedule(after: Self.giveUp) { @MainActor [weak self] in
            guard let self, self.generation == generation, case .asked? = self.wait, let cause = self.owes,
                  let page = self.page else { return }
            self.generation &+= 1 // its answer, if it still comes, is dropped
            self.wait = nil
            guard let now = self.drawableSize else { return }
            self.arrived(Arrival(cause: cause, size: now, held: self.heldSize, milliseconds: self.owedMilliseconds, gaveUp: true),
                         at: page)
            self.heldSize = nil
        }
    }

    private var owedMilliseconds: Double { (ProcessInfo.processInfo.systemUptime - owedSince) * 1_000 }

    /// The owed paint is given: kept, logged, and the page counts as painted.
    private func arrived(_ arrival: Arrival, at page: PageWebView) {
        owes = nil
        lastArrival = arrival
        let held = arrival.held.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-"
        Self.logger.info("""
            page \(page.descriptor.id, privacy: .public) frame at \(Int(arrival.size.width))x\(Int(arrival.size.height)) \
            after \(Int(arrival.milliseconds)) ms (\(arrival.cause.rawValue, privacy: .public), held \(held, privacy: .public), \
            \(arrival.gaveUp ? "not confirmed" : "confirmed", privacy: .public))
            """)
        page.notePainted()
    }

    private func answer() {
        guard size != nil, !waiters.isEmpty else { return }
        let ready = waiters
        waiters = []
        ready.forEach { $0() }
    }
}

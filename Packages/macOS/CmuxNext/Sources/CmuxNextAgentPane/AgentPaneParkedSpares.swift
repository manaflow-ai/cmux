public import AppKit
public import CmuxNextPages
public import CmuxNextWakeups

/// The parked pages of the New Tab spare pool (CmuxNextApp's `NewTabSparePool` holds one of these): when they are
/// laid out, when their covers are taken and when their split frames are rendered.
///
/// A parked page is out of sight, so each of those is main-thread time for pixels nobody sees, and a Chromium page is
/// shown and hidden for each one (its view and its child window unhidden for a frame). The pool used to do them where
/// their cause was: a fit 120 ms after every pane layout change (in the frames of a tab open, a close, a split), a
/// fit back in a Cmd-T's own turn when a split prefetch ran, a frame and a cover per answer of the chat list, and
/// three split renders per change of it (several a second while chats stream). Now:
///
/// - nothing here lays a page out in its caller's turn. Callers say what happened (``request(pushingBack:)``,
///   ``acted()``, ``layoutChanged(moving:)``, ``coversChanged()``, ``contentChanged()``) and the work waits for a turn
///   at rest (``AgentPaneParkedWork``: ``quiet`` after the last action, and the App not busy);
/// - a turn does one thing: the fit to the pane a Cmd-T fills (one layout per parked page, however many layout
///   changes came since the last turn, and none when the size is the same), or the covers that are missing or old, or
///   the start of a split prefetch, whose renders then take a turn each;
/// - the pictures of a parked page (its cover, its split frames) are for the person's next Cmd-T, so they are taken
///   for a person who acts: one cover for each page the warm makes, and the rest only after input of theirs
///   (`Host.inputs`, `Host.whenInput`). A chat list that changes while nobody touches the app takes none, however
///   often it answers, and neither does a tab or a split a script opens;
/// - what the page draws decides when they are taken: a cover only once the chat list rested, split frames once it
///   rested longer (``AgentPaneContentRest``), one attempt per content. A picture of a list that changes again at
///   once is dropped with the change.
///
/// The one layout outside a turn at rest is ``park(in:forPage:)`` for a page: in the warm's own turn (quiet input, or
/// the refill an open's settle starts), before the page it sizes the parking for is made.
///
/// ```swift
/// let parked = AgentPaneParkedSpares(parking: parking, on: mainWork, host: .init(
///     size: { pane.contentSize }, busy: { input.inputUnderWay }, inputs: { input.inputCount }, whenInput: { input.onInput = $0 },
///     views: { slot.all }, splits: { _ in nil }))
/// parked.layoutChanged(moving: false) // a tab opened: no layout now, one fit at rest
/// ```
@MainActor
public final class AgentPaneParkedSpares {
    /// What a turn reads from the pool's owner: the App's geometry and state.
    public struct Host {
        /// The size of the pane content a Cmd-T fills (the target window's focused pane); nil: the window content's.
        public var size: @MainActor () -> CGSize?
        /// The app is busy: an open is in flight, the person's input has not rested, the target window's layout moves.
        public var busy: @MainActor () -> Bool
        /// How many input events of the person the app dispatched so far (keys, presses, scrolls: a count that only
        /// grows). Pictures are taken again only when it grew since the last ones.
        public var inputs: @MainActor () -> Int
        /// Registers what runs at each of those events, in the event's own turn (the App's input dispatch context).
        public var whenInput: @MainActor (@escaping @MainActor () -> Void) -> Void
        /// The parked spares.
        public var views: @MainActor () -> [AgentPaneView]
        /// The split frames worth taking for a spare now; nil for none (no pane, a motion, not the next spare).
        public var splits: @MainActor (AgentPaneView) -> Splits?
        /// Runs a turn's fit inside the App's bench span of that name (`pool.fit`).
        public var span: @MainActor (String, () -> Void) -> Void
        /// The youngest page the pool holds over its capacity, out of its queue, or nil (``AgentPaneSpareSlot/takeSurplus()``).
        public var surplus: @MainActor () -> AgentPaneView?
        /// A closed page came back and is in the parking view now (``AgentPaneParkedSpares/settleReturned()``): the pool
        /// gives it the spare's context and its place in the queue. False: the pool has no room for it by now, or
        /// may hold no page; the page is closed.
        public var returned: @MainActor (AgentPaneView) -> Bool

        public init(size: @escaping @MainActor () -> CGSize?, busy: @escaping @MainActor () -> Bool, inputs: @escaping @MainActor () -> Int,
                    whenInput: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { _ in },
                    views: @escaping @MainActor () -> [AgentPaneView], splits: @escaping @MainActor (AgentPaneView) -> Splits?,
                    span: @escaping @MainActor (String, () -> Void) -> Void = { $1() }, surplus: @escaping @MainActor () -> AgentPaneView? = { nil },
                    returned: @escaping @MainActor (AgentPaneView) -> Bool = { _ in true }) {
            (self.size, self.busy, self.inputs, self.whenInput, self.views, self.splits, self.span) = (size, busy, inputs, whenInput, views, splits, span)
            (self.surplus, self.returned) = (surplus, returned)
        }
    }

    /// The sizes a split of the target pane gives a new pane there, for the split prefetch.
    public struct Splits {
        /// The size the page is parked at (the pane content a Cmd-T fills).
        public var full: CGSize
        /// The pane content sizes of a split to the right and one below.
        public var sizes: [CGSize]
        /// What the frames are for besides the page, its content and its appearance: the pane and its selected tab.
        public var identity: [AnyHashable]
        /// The sizes still to render, given the ones whose frames are held (the App asks Rust: `NewPlacementPlan`).
        public var renders: @MainActor (_ cached: [CGSize]) -> [CGSize]
        /// Whether the pane and the page are still the ones the prefetch started for.
        public var valid: @MainActor () -> Bool

        public init(full: CGSize, sizes: [CGSize], identity: [AnyHashable], renders: @escaping @MainActor ([CGSize]) -> [CGSize],
                    valid: @escaping @MainActor () -> Bool) {
            (self.full, self.sizes, self.identity, self.renders, self.valid) = (full, sizes, identity, renders, valid)
        }
    }

    public let parking: PageOffscreenParking
    public let covers: AgentPaneSpareCovers
    /// How long the person's input and the pool's requests rest before a turn (tests shorten it).
    public var quiet: Duration = .milliseconds(750)
    /// The rest of what the parked pages draw (tests shorten its waits).
    public let content: AgentPaneContentRest
    /// The turns at rest. Its owner name is the one the pool's fit had, so the watchdog's records compare.
    public private(set) lazy var work = AgentPaneParkedWork(
        on: scheduler, clock: clock, quiet: { [weak self] in self?.quiet ?? .zero }, held: { [weak self] in self?.host.busy() ?? true })

    /// The closed pages the pool holds over its capacity: closed again one per turn at rest, never in a close's turn.
    public private(set) lazy var surplus = AgentPaneSpareSurplus(on: work, clock: clock) { [weak self] in self?.retireOne() ?? false }

    /// The closed New Tab pages on their way back to the pool: noted in the close's turn, moved here in a later one.
    public let returns = AgentPaneSpareReturns()

    private let scheduler: MainWorkScheduler
    private let clock: any Clock<Duration>
    private let frames: AgentPaneNewTabFrame
    private let host: Host
    private let prefetch = AgentPaneSplitPrefetch()
    /// The covers show another screen than the pages draw, whatever the content (another context, a page that came
    /// back, another size).
    private var coversStale = false
    /// The content generation the covers were last taken at.
    private var covered: UInt64?
    /// The person's input count (`Host.inputs`) the covers were last looked at for, and the split frames. Pictures are
    /// due only when it grew since: a person acted. They start at the count of a launch, so an app nobody touches takes
    /// the picture of each page the warm makes and no other.
    private var coveredFor = 0, splitFor = 0
    /// The content generation the split frames were last looked at for.
    private var splitAt: UInt64?
    /// Whether the split prefetch that runs still renders for the pane and page it started for.
    private var prefetchValid: (@MainActor () -> Bool)?

    /// - Parameters:
    ///   - parking: The pool's parking view.
    ///   - frames: The app's New Tab frames (tests pass their own).
    ///   - scheduler: The app's main-thread scheduler: each turn is one background task on it.
    ///   - clock: The clock of the waits (tests pass their own).
    public init(parking: PageOffscreenParking, covers: AgentPaneSpareCovers = AgentPaneSpareCovers(), frames: AgentPaneNewTabFrame = .shared,
                on scheduler: MainWorkScheduler, clock: any Clock<Duration> = ContinuousClock(), host: Host) {
        (self.parking, self.covers, self.frames, self.scheduler, self.clock, self.host) = (parking, covers, frames, scheduler, clock, host)
        content = AgentPaneContentRest(clock: clock) { [frames] in frames.generation }
        content.onRest = { [weak self] level in self?.rested(level) }
        host.whenInput { [weak self] in self?.personActed() }
    }

    /// Whether a split prefetch renders now (the parking is then at a split's size).
    public var isPrefetching: Bool { prefetch.active }

    /// What was done to the parked pages since the pool was made, for `debug.new_tab` (`parked`): a bench reads it
    /// before and after an action, and the difference is that action's layouts of pages nobody sees and its Chromium
    /// show and hide flips (``PageOffscreenParking/Counts``, ``AgentPaneNewTabPrefetch/Counts``,
    /// ``AgentPaneParkedWork/Counts``), with the refills' makes and holds (`refills`) and the size of the pane a Cmd-T
    /// fills now (0 for none).
    public func report(refills: AgentPaneSpareRefiller.Counts = .init()) -> [String: Double] {
        let parked = parking.counts, splits = prefetch.counts, turns = work.counts, target = host.size()
        return [
            "refill_makes": Double(refills.makes), "refill_held_input": Double(refills.heldForInput),
            "refill_held_open": Double(refills.heldForOpen), "target_width": Double(target?.width ?? 0), "target_height": Double(target?.height ?? 0),
            "pages": Double(parking.subviews.count), "fits": Double(parked.fits), "resizes": Double(parked.resizes),
            "pages_resized": Double(parked.pagesResized), "page_layouts": Double(parked.pageLayouts),
            "visibility_flips": Double(parked.visibilityFlips), "visibility_hides": Double(parked.hides),
            "chrome_layouts": Double(parked.chromeLayouts), "fit_ms": parked.fitMilliseconds, "flip_ms": parked.flipMilliseconds,
            "prefetch_starts": Double(splits.starts), "prefetch_renders": Double(splits.renders),
            "prefetch_restores": Double(splits.restores), "prefetch_finished": Double(splits.finished),
            "prefetch_invalidated": Double(splits.invalidated), "frame_generation": Double(frames.generation), "surplus_retired": Double(surplus.retired),
            "work_requests": Double(turns.requests), "work_turns": Double(turns.turns), "work_waits": Double(turns.waits),
            "work_pending": work.isPending ? 1 : 0, "content_rest": Double(content.level.rawValue),
            "covers_due": coversDue ? 1 : 0, "splits_due": splitsDue ? 1 : 0, "inputs": Double(host.inputs()),
            "returns_noted": Double(returns.counts.noted), "returns_moved_now": Double(returns.counts.movedNow),
            "returns_released": Double(returns.counts.released), "returns_settled": Double(returns.counts.settled),
            "returns_moved_at_settle": Double(returns.counts.movedAtSettle), "returns_left": Double(returns.counts.left),
            "returns_pending": Double(returns.pending()),
        ]
    }

    /// Something changed what the parked pages should be: the next turn at rest looks. Nothing is laid out here, and
    /// any number of calls leave one turn. `pushingBack` false: the pool's own follow-up, or a content change (it
    /// must not push the rest back for ever while chats stream).
    public func request(pushingBack: Bool = true) {
        guard parking.superview != nil else { return }
        work.schedule("fit", pushingBack: pushingBack) { [weak self] in self?.turn() }
    }

    /// A closed page's tab was released and the pool takes the page back. `atRest` (the app's releases): nothing is
    /// moved or laid out here, in a close's or a release's own turn. The page waits where its pane left it, hidden,
    /// and ``settleReturned()`` makes it a spare in a turn at rest, which this pushes back. Otherwise it is made a
    /// spare at once (a caller that needs it in the queue now). False, with nothing noted, for a page that is not in
    /// the parking view's window.
    public func released(_ view: AgentPaneView, atRest: Bool) -> Bool {
        guard returns.released(view, in: parking, of: parking.window) else { return false }
        if atRest { work.schedule(Self.returnKey) { [weak self] in self?.settleReturned() } } else { settleReturned() }
        return true
    }

    private static let returnKey = "return"

    /// The oldest closed page whose release came moves into the parking view and becomes a spare (`Host.returned`):
    /// one page a call. Its callers: a turn at rest (``released(_:atRest:)``); the pool's warm, before it makes a
    /// page that this one stands for; a New Tab key that finds no page ready. A split prefetch ends with no layout,
    /// and the page keeps its pane's size until the fit of a turn at rest. The page after it takes a turn of its own.
    /// Promotes pending closed New Tab pages until a parked spare matches `ready` or no returns remain.
    public func settleReturns(until ready: (AgentPaneView) -> Bool) {
        while returns.pending() > 0 && !host.views().contains(where: ready) {
            let before = returns.pending()
            settleReturned()
            if returns.pending() >= before { break }
        }
    }

    public func settleReturned() {
        guard let view = returns.next(in: parking, of: parking.window) else { return }
        acted()
        if host.returned(view) {
            coversChanged()
            surplus.returned() // over capacity it stays a while, then is closed at rest
        } else {
            covers.forget(view)
            returns.closed(view)
        }
        if returns.pending() > 0 { work.schedule(Self.returnKey, pushingBack: false) { [weak self] in self?.settleReturned() } }
    }

    /// A Cmd-T took a parked page, or a closed page came back (their own turns): a split prefetch ends with no
    /// layout, and what stays parked is looked at in a turn at rest, which this pushes back. A page a prefetch left
    /// at a split's size is sized by the pane that took it.
    public func acted() {
        prefetch.cancel()
        request()
    }

    /// The pane the pages are parked for changed its size or its place (every frame of a divider drag calls this). A
    /// split prefetch ends when the layout moves (no layout here).
    public func layoutChanged(moving: Bool) {
        if moving { prefetch.cancel() }
        request()
    }

    /// The parked pages draw another screen than their covers show (they took another context, a closed page came
    /// back): the covers are taken again in a turn at rest.
    public func coversChanged() {
        coversStale = true
        request()
    }

    /// A parked page's chat list answered: its cover is taken again once the list rested, however often it answers,
    /// and only for a person who acts.
    public func contentChanged() {
        guard coveredFor != host.inputs() || splitsDue else { return } // nobody acted: not even a timer
        content.note()
    }

    /// The person did something (a key, a press, a scroll; `Host.whenInput` calls this in the event's own turn, so it
    /// is three compares): when the pictures of the parked pages are old, a turn at rest takes them again. Nothing
    /// old: nothing is asked, however much they type.
    public func personActed() {
        let now = frames.generation
        guard coversStale || covered != now || splitAt != now, !work.waits(for: "fit") else { return }
        request(pushingBack: false)
    }

    /// Takes `view`'s cover once it painted (the warm calls it for the page it made; turns at rest for the others).
    /// Not while a split prefetch renders: its end takes the cover.
    public func snapshot(_ view: AgentPaneView) {
        guard !prefetch.active else { return }
        covered = frames.generation
        content.note()
        covers.capture(view, frames: frames, parked: { [weak self] view in self?.holds(view) == true }, stale: { [weak self] _ in self?.contentChanged() }) { [weak self] in
            // The cover is in: when the content rested long, a turn looks for split frames to take.
            if let self, splitsDue, content.level == .long { request(pushingBack: false) }
        }
    }

    /// Puts the parking view in `content` (the target window's content view), below its other views. It follows
    /// neither the window's size nor the pane's while hidden: its pages take the target pane's size in a turn at rest,
    /// not here (a key window change's own turn).
    ///
    /// `forPage`: the warm's own turn, before it makes a page. The parking view takes the target pane's size now, so
    /// the page is laid out once, at the size a Cmd-T shows it at.
    public func park(in content: NSView, forPage: Bool = false) {
        if parking.superview !== content {
            parking.autoresizingMask = []
            content.addSubview(parking, positioned: .below, relativeTo: nil)
        }
        guard forPage else { return request() }
        prefetch.cancel()
        let size = host.size() ?? content.bounds.size
        if parking.frame != PageOffscreenParking.frame(in: content.bounds, size: size) { parking.fit(to: size) }
    }

    /// Closes the youngest page over the pool's capacity: its cover goes, it leaves the window, its page and the
    /// page's window are torn down. One call, one page. Whether there was one.
    private func retireOne() -> Bool {
        guard let view = host.surplus() else { return false }
        host.span("pool.retire") {
            covers.forget(view)
            view.removeFromSuperview()
            view.close()
        }
        return true
    }

    /// The pool dropped its pages.
    public func forget() {
        prefetch.forget()
        surplus.cancel()
        work.cancelAll()
        content.reset()
        (coversStale, covered, splitAt, prefetchValid) = (false, nil, nil, nil)
    }

    private func holds(_ view: AgentPaneView) -> Bool { view.superview === parking && host.views().contains { $0 === view } }

    /// Whether covers are due: one is old (or was never taken), and the person acted since they were last looked at.
    private var coversDue: Bool {
        coveredFor != host.inputs() && (coversStale || covered != frames.generation || host.views().contains { $0.redraw.newTabFrameCaptureChanged == nil })
    }

    /// Whether the split frames are due: the person acted since they were last looked at.
    private var splitsDue: Bool { splitFor != host.inputs() }

    /// What the pages draw rested: when pictures are due, a turn takes them (the covers at the short rest, the split
    /// frames at the long one). Nobody acted: nothing is asked, whatever the list did.
    private func rested(_ level: AgentPaneContentRest.Level) {
        guard coversDue || (level == .long && splitsDue) else { return }
        request(pushingBack: false)
    }

    /// One turn at rest, the only place parked pages are laid out after they are made. A split prefetch that still
    /// renders for this pane and page keeps the parking (its end asks for a turn); a stale one ends here and this
    /// turn's fit puts the page back at its pane's size: one layout, where the prefetch's own cancel fitted it back
    /// and the pool's fit then fitted it again.
    private func turn() {
        guard let content = parking.superview else { return }
        if prefetch.active {
            guard prefetchValid?() != true else { return }
            prefetch.cancel()
        }
        let size = host.size() ?? content.bounds.size, views = host.views()
        var worked = false
        host.span("pool.fit") { worked = fit(in: content, to: size, views: views) }
        // Split frames only in a turn that did nothing else, for a person who acted, of content that rested long.
        guard !worked, splitsDue else { return }
        self.content.note()
        guard self.content.level == .long else { return } // the content's long rest asks for a turn
        (splitFor, splitAt) = (host.inputs(), frames.generation)
        _ = views.first { startSplits($0) }
    }

    /// The parking view and the spares take `size` when they have another (one layout of each parked page; none when
    /// the size is the same, which is every tab open and close). The covers that are old or missing are taken again
    /// when the person acted since the last look and what the pages draw rested: a cover of a chat list that changes
    /// again at once is dropped with the change. Whether it did either.
    private func fit(in content: NSView, to size: CGSize, views: [AgentPaneView]) -> Bool {
        let sized = parking.frame == PageOffscreenParking.frame(in: content.bounds, size: size) && views.allSatisfy { $0.frame == parking.bounds }
        if !sized {
            parking.fit(to: size)
            coversStale = true // no picture is of this size
        }
        guard coversDue else { return !sized }
        self.content.note()
        guard self.content.level >= .short else { return !sized } // the content's rest asks for a turn
        let old = coversStale || covered != frames.generation
        let retaken = views.filter { old || $0.redraw.newTabFrameCaptureChanged == nil }
        (coversStale, coveredFor) = (false, host.inputs())
        if retaken.isEmpty { covered = frames.generation } // no page to picture: nothing is old
        retaken.forEach(snapshot)
        return !sized || !retaken.isEmpty
    }

    /// Starts the split prefetch for `view` when frames of its pane's split sizes are missing: one attempt per page,
    /// content, appearance, pane and sizes. Each later render, and the fit back at the end, takes a turn of its own.
    private func startSplits(_ view: AgentPaneView) -> Bool {
        guard !prefetch.active, view.superview === parking, view.model.hasPainted, let splits = host.splits(view) else { return false }
        let appearance = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), generation = frames.generation
        let cached = splits.sizes.filter { frames.picture(size: $0, appearance: appearance, screen: view.model.newTab) != nil }
        let attempt: [AnyHashable] = [ObjectIdentifier(view), generation, splits.full.width, splits.full.height, appearance?.rawValue ?? ""]
            + splits.identity + splits.sizes.flatMap { [AnyHashable($0.width), AnyHashable($0.height)] }
        let ended: @MainActor () -> Void = { [weak self] in
            self?.prefetchValid = nil
            self?.request(pushingBack: false)
        }
        let started = prefetch.start(
            view: view, parking: parking, covers: covers, frames: frames, appearance: appearance, generation: generation,
            full: splits.full, plan: splits.renders(cached), attempt: attempt,
            turn: { [weak self] step in self?.work.schedule("prefetch", pushingBack: false, step) },
            valid: splits.valid, finished: ended, invalidated: ended)
        if started { prefetchValid = splits.valid }
        return started
    }
}

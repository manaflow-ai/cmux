public import AppKit
public import CmuxNextDesign
public import CmuxNextPages
import CmuxNextWakeups

/// Content that draws nothing until its document paints (an agent page is
/// transparent until then). A pane switching to it keeps what it showed
/// until it paints, instead of showing an empty pane in between.
@MainActor
public protocol PaneFirstPaintGated: AnyObject {
    var awaitsFirstPaint: Bool { get }
    /// It has drawn no frame at all yet (not one that only waits to draw again at a new size).
    var neverPainted: Bool { get }
    /// Runs `body` once the content has painted (now if it has).
    func whenFirstPainted(_ body: @escaping () -> Void)
    /// Optional tighter hold deadline for this content (nil uses ``PanePaintHold/limit``).
    var paintHoldLimit: Duration? { get }
    /// A hold's short limit passed before it painted: it shows the picture it keeps of itself (a chat's or New Tab page's
    /// last frame) under it until it paints, and says true. False: it has none (a brand-new chat), and the hold keeps
    /// what it showed for it, as long as before (``PanePaintHold/limit``), rather than show a clear or empty frame.
    func standInUntilPainted() -> Bool
}

extension PaneFirstPaintGated {
    public var neverPainted: Bool { awaitsFirstPaint }
    public var paintHoldLimit: Duration? { nil }
    public func standInUntilPainted() -> Bool { false }
}

/// Content that draws in a window of its own over its view (a Chromium page). A hold's alpha does not hide such a
/// window, so the hold has it hidden, and a hidden Chromium page draws no frame: one that waits to draw again at a new
/// size (a chat or New Tab page moved to another pane) never answered, and its pane showed the tab before it until
/// the hold's limit, 500 ms (Leo 2026-11-22: "panes moving back and forth between splits ... slow ... jitters").
/// It draws out of sight for the hold instead, and comes back in the transaction that ends the hold.
@MainActor
public protocol PanePaintHoldUnseen: AnyObject {
    /// A hold made this content unseen until it painted. True when it now draws out of sight; the hold then calls
    /// ``endDrawingUnseen()`` when it ends. False: it stays as it is (nothing of its own to draw, or held already).
    func drawUnseenForPaintHold() -> Bool
    /// The hold ended: back in place, in the caller's transaction.
    func endDrawingUnseen()
}

/// A page tab's view: its page's placement draws it out of sight for a hold (``PageUnseenPlacement``).
@MainActor
public protocol PanePaintHoldPagePlacing: PanePaintHoldUnseen {
    var pagePlacement: PageUnseenPlacement { get }
}

extension PanePaintHoldPagePlacing {
    public func drawUnseenForPaintHold() -> Bool { pagePlacement.drawUnseen() }
    public func endDrawingUnseen() { pagePlacement.endUnseen() }
}

/// The outgoing view a container (a pane, or the window's content area
/// under a top page) keeps on screen while the incoming one, above it and
/// invisible, has not painted.
@MainActor
public final class PanePaintHold {
    /// The longest a pane's outgoing tab stays: a page that never reports its
    /// first frame shows as it is after this.
    public static let limit: Duration = .milliseconds(500)

    /// `count` frames of a display that draws `framesPerSecond` (33 ms for two at 60 Hz, 17 ms at 120 Hz).
    public static func frames(_ count: Int, at framesPerSecond: Int) -> Duration {
        .nanoseconds(Int64(count) * 1_000_000_000 / Int64(max(1, framesPerSecond)))
    }

    /// How often `view`'s screen draws: its window's screen, else the key window's, else the first screen's, else 60 Hz.
    public static func framesPerSecond(of view: NSView) -> Int {
        let rate = view.window?.screen?.maximumFramesPerSecond ?? WindowlessScreen { $0.maximumFramesPerSecond }.value ?? 60
        return rate > 0 ? rate : 60
    }

    private let owner: String
    /// How many frames of the host's screen a hold lasts at most; nil: ``limit``.
    private let frames: Int?
    /// The longest a hold with `frames` keeps the view before one that has drawn nothing (``drewNothing(_:)``), in
    /// place of ``limit``, at which that view showed as an empty pane. Nil: ``limit``.
    public var firstDrawLimit: Duration? = PanePaintHold.firstDrawDefault
    /// Lies over the content while a hold is past ``limit``: a loading mark, and the pointer (``PaintHoldWaitCover``).
    private var waitCover: PaintHoldWaitCover?
    /// The hold under way ends at ``limit`` as it always did, whatever its incoming view has drawn: a close made its
    /// swap (`endsAtLimit` of ``begin(outgoing:incoming:in:keepingPlaceIn:endsAtLimit:release:ended:)``).
    private var endsAtLimit = false
    /// The kept view that is going for good (``keptLeaves(_:)``): a hold that keeps it ends at ``limit`` as well.
    private weak var leaving: NSView?
    /// Times the limit; a test sets its own before the first hold.
    public var clock: any Clock<Duration> = ContinuousClock() {
        didSet { deadline = DemandTimer(owner: owner, clock: clock) }
    }
    /// How often the screen showing a host draws; a test sets its own.
    public var displayFramesPerSecond: @MainActor (NSView) -> Int = { PanePaintHold.framesPerSecond(of: $0) }

    private weak var outgoing: NSView?
    private weak var incoming: NSView?
    private var token: UInt64 = 0
    private var holding = false
    private var release: ((NSView) -> Void)?
    private var ended: (() -> Void)?
    private var deadline: DemandTimer
    /// Where the outgoing view shows in the container (``begin(outgoing:incoming:in:keepingPlaceIn:endsAtLimit:release:ended:)``).
    private var place: KeptPlace?
    /// Work that waits for the kept view to stop showing (``afterHold(of:_:)``); it outlives a hand-off to the next hold.
    private var afterEnd: [() -> Void] = []
    /// Brings back the incoming view that draws out of sight for this hold (``PanePaintHoldUnseen``).
    private var unseen: (() -> Void)?
    #if DEBUG || CMUX_BENCH_HOOKS
    /// Bench and DEBUG builds: takes one line per hold's begin and end (a pane's hold writes them to the app's input
    /// journal, `debug.journal`), so a run says how long each hold kept the view before it and whether it ended with
    /// the incoming view's paint. Nil: nothing is built or kept.
    private let journal: (@MainActor (String) -> Void)?
    /// The hold under way: when it began and what its begin line said of it.
    private var journalled: (began: ContinuousClock.Instant, what: String)?
    #endif

    /// The incoming view that drew out of sight is back in place, and nothing lies over the content (``waitCover``).
    private func showUnseen() {
        waitCover?.removeFromSuperview()
        waitCover = nil
        let back = unseen
        unseen = nil
        back?()
    }

    private struct KeptPlace {
        weak var view: NSView?
        weak var host: NSView?
        weak var container: NSView?
        /// The view's frame in the container's coordinates, and the container's size then.
        let frame: NSRect
        let containerSize: NSSize
        let autoresizingMask: NSView.AutoresizingMask
    }

    /// `frames`: a hold ends after that many frames of its host's screen (two for the window's workspace swap: 33 ms at
    /// 60 Hz, 17 ms at 120 Hz) when every page still waiting in the incoming view then shows its picture
    /// (``PaneFirstPaintGated/standInUntilPainted()``); one without a picture keeps it to ``limit``, and one that has
    /// drawn nothing to ``firstDrawLimit``. Nil: ``limit``.
    /// `journal`: bench and DEBUG builds give it one line per hold's begin and end; other builds never call it.
    public init(owner: String, frames: Int? = nil, journal: (@MainActor (String) -> Void)? = nil) {
        self.owner = owner
        self.frames = frames
        #if DEBUG || CMUX_BENCH_HOOKS
        self.journal = journal
        #endif
        deadline = DemandTimer(owner: owner)
    }

    /// The short limit of a hold in `host` (``limit`` without `frames`).
    private func firstLimit(in host: NSView) -> Duration {
        frames.map { min(Self.limit, Self.frames($0, at: displayFramesPerSecond(host))) } ?? Self.limit
    }

    /// Whether `view` replacing `hosted` waits for its first frame. Content
    /// that hid itself when withdrawn (an internal page) has nothing to keep.
    public static func holds(_ view: NSView?, replacing hosted: NSView?) -> Bool {
        guard let hosted, let view, hosted !== view, !hosted.isHidden else { return false }
        return (view as? PaneFirstPaintGated)?.awaitsFirstPaint == true
    }

    /// `incoming` (moved above `outgoing` in `host`) stays invisible until it
    /// paints or ``limit`` passes; `outgoing` stays shown until then.
    /// `release` takes `outgoing` away when the hold ends.
    /// `ended` runs when it ends, with or without an outgoing view left to release.
    /// `container`: `outgoing` keeps its place in it until the swap (``placeKept()``), whatever frame `host` takes.
    /// `endsAtLimit`: a close made this swap (a workspace it replaces is being closed): the hold ends at ``limit`` as
    /// it always did, whatever `incoming` has drawn. A close is not made to wait for a draw.
    public func begin(outgoing: NSView, incoming: NSView, in host: NSView, keepingPlaceIn container: NSView? = nil,
                      endsAtLimit: Bool = false, release: @escaping (NSView) -> Void, ended: (() -> Void)? = nil) {
        guard let gated = incoming as? PaneFirstPaintGated else { return }
        keepPlace(of: outgoing, in: host, container: container)
        token &+= 1
        let token = token
        self.outgoing = outgoing
        self.incoming = incoming
        holding = true
        self.release = release
        self.ended = ended
        self.endsAtLimit = endsAtLimit
        if incoming.superview === host {
            host.addSubview(incoming, positioned: .above, relativeTo: outgoing)
        }
        incoming.alphaValue = 0
        showUnseen() // a hold that this one replaces
        // The incoming view itself, which its container judged to wait for its frame (``holds(_:replacing:)``): a page
        // inside a larger view that a hold keeps unseen (a workspace) stays hidden in place, as before.
        if let content = incoming as? any PanePaintHoldUnseen, content.drawUnseenForPaintHold() {
            unseen = { [weak content] in content?.endDrawingUnseen() }
        }
        PageWebView.syncChromiumVisibility(in: incoming)
        #if DEBUG || CMUX_BENCH_HOOKS
        ChatOpenTrace.shared.mark(.holdBegin, view: incoming)
        journalBegin(incoming, gated)
        #endif
        gated.whenFirstPainted { [weak self] in self?.end(token) }
        // A later hold replaces this deadline; the token keeps it to its own hold. A hand-off to the next swap starts the
        // next one's own limit: a run of swaps faster than the limit keeps one view on screen and never shows the views it
        // passes over (ending holds mid-burst showed each one and started a new hold on it, cmux#44329).
        let cap = gated.paintHoldLimit ?? Self.limit
        let first = min(cap, firstLimit(in: host))
        let rest = cap > first ? cap - first : .zero
        deadline.schedule(after: first) { @MainActor [weak self] in
            self?.firstLimitPassed(token, rest: rest)
        }
    }

    /// The short limit passed before `incoming` painted: the pages still waiting in it stand in with their pictures
    /// (``standsIn(_:)``) and it shows now, in one frame. When one has no picture, it shows when it paints, or `rest`
    /// later as ``limitPassed(_:)`` says.
    private func firstLimitPassed(_ token: UInt64, rest: Duration) {
        guard holding, self.token == token, let incoming else { return }
        guard Self.standsIn(incoming) || rest <= .zero else {
            return deadline.schedule(after: rest) { @MainActor [weak self] in self?.limitPassed(token) }
        }
        end(token)
    }

    /// ``limit`` passed before `incoming` painted. One that has drawn nothing would show now as an empty pane or a
    /// page's loading cover: a hold with `frames` keeps the view before it until it draws, ``firstDrawLimit`` at most,
    /// under a cover that shows a loading mark and takes the pointer (``PaintHoldWaitCover``), its unpainted pages
    /// drawing out of sight from here on (``drawUnpaintedUnseen(in:)``). Any other shows as it is, as before, and so
    /// does every one when a close made the swap or the kept view is going for good (`endsAtLimit`,
    /// ``keptLeaves(_:)``): a close is not made to wait for a draw.
    private func limitPassed(_ token: UInt64) {
        guard holding, self.token == token, frames != nil, !endsAtLimit, leaving !== outgoing, let incoming, let host = incoming.superview,
              let bound = firstDrawLimit, bound > Self.limit, Self.drewNothing(incoming) else { return end(token) }
        waitCover = PaintHoldWaitCover.lay(over: incoming, in: host)
        drawUnpaintedUnseen(in: incoming)
        deadline.schedule(after: bound - Self.limit) { @MainActor [weak self] in self?.end(token) }
    }

    /// Whether every page still waiting in `view` shows a picture of itself now (asking each that never painted,
    /// ``PaneFirstPaintGated/standInUntilPainted()``); `view` itself when it holds no such page (a pane's incoming tab).
    /// A chat that drew before and waits to draw at a new size has no picture at that size (Leo 2026-10-20: "we
    /// shouldn't be having these wild layout shifts"): false.
    /// A pane in `view` with no view for its selected tab yet has no picture either (``UnshownPanes``): false.
    static func standsIn(_ view: NSView) -> Bool {
        guard UnshownPanes(in: view).panes.isEmpty else { return false }
        var pages: [any PaneFirstPaintGated] = [], resized = false
        let clips = !view.bounds.isEmpty
        func visit(_ parent: NSView) {
            for child in parent.subviews where !child.isHidden && child.alphaValue > 0 {
                guard let page = child as? any PaneFirstPaintGated else { visit(child); continue }
                guard page.awaitsFirstPaint, !clips || child.convert(child.bounds, to: view).intersects(view.bounds) else { continue }
                if page.neverPainted { pages.append(page) } else { resized = true }
            }
        }
        visit(view)
        guard !resized else { return false }
        guard !pages.isEmpty else { return (view as? any PaneFirstPaintGated)?.standInUntilPainted() ?? false }
        // Every page is asked, so each one with a picture shows it even when another has none.
        return pages.map { $0.standInUntilPainted() }.allSatisfy { $0 }
    }

    /// The view this hold keeps on screen, while it holds.
    public var kept: NSView? { holding ? outgoing : nil }
    /// Whether this hold keeps `view` unseen now: it is the incoming view of the hold under way.
    public func keepsUnseen(_ view: NSView) -> Bool { holding && incoming === view }

    /// `content` was made inside the incoming view while this hold keeps that view unseen (the first view of a pane in
    /// a workspace the window holds): it draws out of sight like the hold's own incoming content
    /// (``PanePaintHoldUnseen``), and comes back in the transaction that ends the hold. Nothing when no hold runs.
    public func drawUnseen(_ content: any PanePaintHoldUnseen) {
        guard holding, content.drawUnseenForPaintHold() else { return }
        let back = unseen
        unseen = { [weak content] in
            back?()
            content?.endDrawingUnseen()
        }
    }
    /// Retires any visible `eligible` subview in `host` other than `content` and `kept` (prevents dead text overlap).
    public func retireOrphans(in host: NSView, keeping content: NSView?, eligible: (NSView) -> Bool, retire: (NSView) -> Void) {
        for subview in host.subviews where !subview.isHidden && eligible(subview) && subview !== content && subview !== kept { retire(subview) }
    }

    /// Runs `body` when `view`, which this hold keeps on screen, stops showing (the incoming view showed); false when
    /// this hold keeps no such view and the caller goes on now. A kept workspace closed meanwhile is torn down then,
    /// not under the incoming one that has not painted (an empty frame until it did).
    public func afterHold(of view: NSView, _ body: @escaping () -> Void) -> Bool {
        guard kept === view else { return false }
        afterEnd.append(body)
        return true
    }

    /// `view`, which this hold keeps, is going for good: a closed workspace, whose teardown waits for the hold's end
    /// (``afterHold(of:_:)``). The hold, and any it is handed on to, ends at ``limit`` as it always did, whatever its
    /// incoming view has drawn; one already past ``limit`` ends in the next turn.
    func keptLeaves(_ view: NSView) {
        guard kept === view else { return }
        leaving = view
        if waitCover != nil { deadline.schedule(after: .zero) { @MainActor [weak self, token] in self?.end(token) } }
    }

    /// A newer swap that waits too takes over: the incoming view, which never
    /// showed, leaves through `remove`, and ``kept`` stays on screen for the
    /// next hold (no empty frame between two pages that have not painted).
    public func handOff(remove: (NSView) -> Void) {
        guard holding else { return }
        holding = false
        deadline.cancel()
        release = nil
        ended = nil
        showUnseen()
        if let incoming {
            remove(incoming)
            // Page views are reused: one shown later must not stay invisible.
            incoming.alphaValue = 1
            PageWebView.syncChromiumVisibility(in: incoming)
        }
        #if DEBUG || CMUX_BENCH_HOOKS
        journalEnd("handoff", incoming: incoming)
        #endif
        outgoing = nil
        incoming = nil
    }

    /// Ends the hold when the view waiting to show is an agent page opening on a subagent of its chat, and says true:
    /// the chat it keeps moves to its dock beside the subagent at once (main pane layout). Held, the chat showed in the
    /// subagent's pane, at the subagent's width, while its dock waited for it (Lucas 2026-11-30: the parent's page in
    /// the subagent pane, then a shift). The subagent shows its own loading state until its page paints.
    public func endForSubagentPage() -> Bool {
        guard holding, (incoming as? AgentPaneView)?.model.opensOnSubagent == true else { return false }
        end()
        return true
    }

    /// Cancels an active hold on teardown without invoking callbacks, freeing timers and view refs.
    ///
    /// The incoming view can live on in another container: Cmd-N's stand-in pane holds its New Tab page until it
    /// paints, the daemon's pane takes the page over in the same window while the hold still has it clear, and the
    /// stand-in's teardown cancels the hold a frame later. Chromium heard "hidden" while the view was clear, and an
    /// alpha change tells a child window nothing: the new workspace showed its address row over an empty pane, with
    /// no composer, until a workspace switch. So the cancel tells Chromium again, as ``end(_:)`` and
    /// ``handOff(remove:)`` do.
    public func cancel() {
        token &+= 1; holding = false; deadline.cancel()
        release = nil; ended = nil; afterEnd = []
        releasePlace(); showUnseen()
        #if DEBUG || CMUX_BENCH_HOOKS
        journalEnd("cancel", incoming: incoming)
        #endif
        if let incoming {
            incoming.alphaValue = 1
            PageWebView.syncChromiumVisibility(in: incoming)
        }
        outgoing = nil; incoming = nil
    }

    /// Ends the hold (only hold `token`, when given): the outgoing view goes
    /// and the incoming one shows, in one frame.
    public func end(_ token: UInt64? = nil) {
        guard holding, token == nil || self.token == token else { return }
        holding = false
        deadline.cancel()
        let release = release
        let ended = ended
        self.release = nil
        self.ended = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        releasePlace()
        if let outgoing { release?(outgoing) }
        // Shown first: a page back from out of sight never lies in place under a clear view (hidden to Chromium).
        showUnseen()
        incoming?.alphaValue = 1
        if let incoming { PageWebView.syncChromiumVisibility(in: incoming) }
        if let outgoing { PageWebView.syncChromiumVisibility(in: outgoing) }
        ended?()
        // The kept view stopped showing in this transaction: what waited for that (a teardown) goes in it too.
        let after = afterEnd
        afterEnd = []
        after.forEach { $0() }
        CATransaction.commit()
        #if DEBUG || CMUX_BENCH_HOOKS
        if let incoming { ChatOpenTrace.shared.mark(.holdEnd, view: incoming) }
        journalEnd("end", incoming: incoming)
        #endif
        outgoing = nil
        incoming = nil
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// `paint-hold begin owner=… view=… never_painted=0|1 unseen=0|1`: `unseen` says the incoming view draws out of sight
    /// for the hold (``PanePaintHoldUnseen``); 0 for a page that stays in place, where Chromium draws no frame of it.
    private func journalBegin(_ incoming: NSView, _ gated: any PaneFirstPaintGated) {
        guard let journal else { return }
        let what = "owner=\(owner) view=\(type(of: incoming)) never_painted=\(gated.neverPainted ? 1 : 0) unseen=\(unseen == nil ? 0 : 1)"
        journalled = (ContinuousClock.now, what)
        journal("paint-hold begin \(what)")
    }

    /// `paint-hold end|handoff|cancel … ms=N painted=0|1`: how long the hold kept the view before it, and whether the
    /// incoming view had painted when it went (0: the limit, or a newer swap, ended it first). A hold that ended
    /// before the paint writes `paint-hold late-paint … ms_after_end=N` when the view paints: how long the pane showed
    /// a view that had drawn nothing.
    private func journalEnd(_ how: String, incoming: NSView?) {
        guard let journalled else { return }
        self.journalled = nil
        guard let journal else { return }
        let gated = incoming as? any PaneFirstPaintGated, painted = gated?.awaitsFirstPaint == false
        journal("paint-hold \(how) \(journalled.what) ms=\(Self.milliseconds(since: journalled.began)) painted=\(painted ? 1 : 0)")
        guard how == "end", !painted, let gated else { return }
        let ended = ContinuousClock.now, what = journalled.what
        gated.whenFirstPainted { journal("paint-hold late-paint \(what) ms_after_end=\(PanePaintHold.milliseconds(since: ended))") }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let passed = (ContinuousClock.now - start).components
        return Int(passed.seconds) * 1_000 + Int(passed.attoseconds / 1_000_000_000_000_000)
    }
    #endif

    /// The host takes the incoming view's frame at once: the whole pane for a chat whose tools share the tab row, the
    /// area under the strip for a New Tab page, a terminal or a browser. An outgoing view sized with it moved by the
    /// strip's height while it stayed shown: its page, laid out for its old frame, showed shifted with its composer cut
    /// off, and a chat shown again drew a frame laid out at the other height before it snapped back (Leo 2026-11-15:
    /// "there is layout shift here... why..."). It keeps its frame in `container` instead. A hold handed to the next
    /// swap (``handOff(remove:)``) keeps the place its view took first.
    private func keepPlace(of view: NSView, in host: NSView, container: NSView?) {
        if place?.view === view, container != nil, view.autoresizingMask.isEmpty { return }
        releasePlace()
        guard let container, view.superview === host else { return }
        place = KeptPlace(view: view, host: host, container: container, frame: container.convert(view.frame, from: host),
                          containerSize: container.bounds.size, autoresizingMask: view.autoresizingMask)
        view.autoresizingMask = []
    }

    /// Puts the kept view back at its place in the container after the host's frame changed; a container resized during
    /// the hold grows or shrinks it by as much, as autoresizing did.
    public func placeKept() {
        guard let place, let view = place.view, let host = place.host, let container = place.container,
              holding, view === outgoing, view.superview === host else { return }
        var frame = place.frame
        frame.size.width = max(0, frame.width + container.bounds.width - place.containerSize.width)
        frame.size.height = max(0, frame.height + container.bounds.height - place.containerSize.height)
        let target = host.convert(frame, from: container)
        if view.frame != target { view.frame = target }
    }

    /// The kept view resizes with its host again.
    private func releasePlace() {
        guard let kept = place else { return }
        place = nil
        kept.view?.autoresizingMask = kept.autoresizingMask
    }
}

extension AgentPaneView: WorkspacePageRedrawing {
    public var hasDrawnFrame: Bool { model.hasPainted || (model.newTab != nil && model.hasBootPainted) }
    public func whenRedrawn(_ body: @escaping () -> Void) { redraw.when(self, body) }
}

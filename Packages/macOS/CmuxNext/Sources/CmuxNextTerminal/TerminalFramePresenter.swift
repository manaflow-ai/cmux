import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import GhosttyNextKit
import QuartzCore

/// FRAME OWNER REFACTOR S4 (cmux-ad m18, m19: no switch, every terminal's frames go through it; m26: draw ahead): one
/// per window. A terminal's bounds change only in the commit that presents a frame drawn at those bounds. The present and
/// the new bounds go together under `[CATransaction lock]` (Ghostty's call-site rule for `ghostty_surface_host_frame`).
/// A terminal whose size changes asks Ghostty for a frame at the new size (``TerminalSurfaceView/place(_:anchor:)``) and
/// keeps its old bounds and old frame. Just before Core Animation's commit of every main run-loop turn while a request
/// waits (a run-loop observer at ``passOrder``), the presenter's pass asks each waiting terminal for that frame
/// (`ghostty_surface_host_frame`): a drawn one becomes the layer's contents and the view takes the new bounds in that
/// same commit; one not drawn yet keeps both (counted in ``Stats/keeps``, and past ``longKeepTicks`` refreshes in
/// ``Stats/longKeeps``, as data: a late frame stays late and is never a main-thread wait, and the bounds never go without
/// their frame, which would stretch or crop it). The pass never draws and never waits. A layout change that shows in
/// one frame also runs it in the step that placed its panes, for the frames already drawn (``passWithChange()``).
///
/// In a spring the next refresh's size is known: after the pass, each terminal its pane's spring asked to
/// (``TerminalSurfaceView/drawAhead(_:)``) gives Ghostty that size (a key resize's with its grid to the PTY), so the renderer draws it during the
/// refresh and the next pass presents it with its bounds: no refresh is kept after the spring's first. A divider drag or
/// a Reduce Motion jump has no next size: the last bounds and frame stay until the new frame is drawn. Chromium does the
/// same at a resize: the browser compositor shows a new size only with a frame the renderer submitted for it, keeps the
/// old surface until then, and the renderer gets the size before the compositor needs its frame.
///
/// Requests of one refresh form a group that presents together for at most ``groupTicks`` refreshes, so two terminals
/// beside one divider land in the same commit. One refresh after a commit that changed a terminal's shown size, the
/// presenter tells Ghostty that commit is done (`ghostty_surface_host_frame_committed`), so the terminal's echo goes to
/// the screen off the main thread again. A new display scale is the same request: the layer keeps its scale until the
/// frame drawn at the new one shows (``TerminalSurfaceView/holdsScale(_:)``). The lock span holds only the present and
/// the geometry; what follows the new size runs after it (``TerminalSurfaceView/frameDidLand()``).
///
/// The program's redraw: no size waits for it, but for one bounded case (``keepsForRepaint(_:of:age:)``: a zoom over a
/// program seen to clear its primary screen at a new grid). A frame of the new size shows with its bounds as soon as
/// Ghostty drew it, for every kind of resize: a key resize, a divider drag, a window resize, and a split's, close's,
/// zoom's or unzoom's move (that one in the commit that changes the pane, ``ridesCommitMotion(_:)``). The grid goes to
/// the program with the size asked of Ghostty, and what the program draws at that grid shows as it comes. A
/// primary-screen terminal's first frame at the new size is its lines at the new grid. A program-drawn screen
/// (Ghostty's alternate screen) shows the program's last picture at the new size, clipped or padded, never stretched,
/// until the program draws: the program sizes itself in its own time, and nothing here waits for it. A frame Ghostty
/// drew after the program's output at the grid (`GHOSTTY_HOST_FRAME_READY_PROGRAM`) is a ready frame like one of the
/// size only (`READY`). Ghostty wakes the main run loop when a frame completes, so the pass that presents it runs at
/// once, not at the next refresh. The divider and the pane chrome never wait: their layout never asks the presenter.
/// Chromium does the same for a renderer's new size: the compositor keeps the old surface until the renderer submits a
/// frame for the new size, then shows it with its bounds.
final class TerminalFramePresenter {
    /// Refreshes a group of requests waits for its slowest member.
    static let groupTicks: UInt64 = 2
    /// Refreshes a request keeps its old size before its keep counts as long (``Stats/longKeeps``): the 2-refresh
    /// allowance of cmux-ad m18.
    static let longKeepTicks: UInt64 = 2
    /// The pass's run-loop order: just before Core Animation's commit (2,000,000), after the turn's other work.
    static let passOrder: CFIndex = 1_999_999
    /// Refreshes a terminal whose bounds changed without a present is watched for its frame.
    static let watchLimit = 240
    /// Passes a size drawn ahead waits for its terminal's first frame (``TerminalSurfaceView/showsNoFrame``): the commit
    /// after a pass shows that frame, and one more pass is for a display pass that had nothing to draw yet. A size that
    /// still waits then is dropped, and the terminal's next placement asks its own.
    static let firstFramePasses = 2
    /// What the presenters did, cumulative (diagnostics and tests).
    struct Stats: Equatable {
        var passes = 0
        /// Requests that took their bounds with their frame in one commit.
        var presented = 0
        /// Passes that kept a request at its old size (its frame was not drawn yet).
        var keeps = 0
        /// Passes that kept a ready request because another of its group was not ready.
        var groupWaits = 0
        /// Passes that kept a request longer than ``longKeepTicks`` refreshes (its frame is late; it still keeps).
        var longKeeps = 0
        /// Passes that kept a zooming terminal's drawn frame of its new size for its program's repaint
        /// (``keepsForRepaint(_:of:age:)``).
        var repaintKeeps = 0
        /// Sizes drawn ahead of a spring's next refresh (``TerminalSurfaceView/applyAhead(unshown:)``).
        var drawnAhead = 0
        /// Passes that kept a size drawn ahead back because its terminal showed no frame yet (``firstFramePasses``).
        var firstFrameWaits = 0
        /// Passes run in the step that placed a layout change's panes (``passWithChange()``); not in ``passes``.
        var changePasses = 0
        var longestPass: Duration = .zero
    }

    /// What this window's presenter did, cumulative.
    private(set) var stats = Stats()

    struct Request {
        weak var view: TerminalSurfaceView?
        /// The refresh it was made in: its group.
        var epoch: UInt64
        /// A size drawn ahead: the passes it has waited for its terminal's first frame (``firstFramePasses``).
        var firstFrameWaits = 0
    }

    private struct Watch {
        weak var view: TerminalSurfaceView?
        var ticks = 0
        /// It landed in ``passWithChange()``: its commit is still to come, and is reported after its turn's pass.
        var beforeItsCommit = false
    }

    private struct GridReports {
        weak var coalescer: TerminalGridReportCoalescer?
    }

    private weak var window: NSWindow?
    var requests: [ObjectIdentifier: Request] = [:]
    /// Terminals whose shown size changed outside a present (a first frame, a reveal, a fallback), until their layer
    /// shows the host size.
    private var watched: [ObjectIdentifier: Watch] = [:]
    /// Terminals whose shown size changed in a commit that is done by the next refresh.
    private var commits: [ObjectIdentifier: Watch] = [:]
    private var epoch: UInt64 = 0
    /// Terminals whose spring's next size goes to Ghostty after this turn's pass (``drawAhead(_:)``); one whose frame
    /// still waits keeps its entry until that frame lands, and one that shows no frame yet until its first frame shows
    /// (``firstFramePasses``).
    private var aheads: [ObjectIdentifier: Request] = [:]
    /// Terminals' grid-report windows that end at a refresh (``TerminalGridReportCoalescer/frameTicked()``).
    private var gridReports: [ObjectIdentifier: GridReports] = [:]
    /// The pass before each commit, installed while a request waits.
    private var passObserver: MainRunLoopObserver?
    /// A request came since the last pass.
    var requestedSincePass = false
    /// The pass runs in the step that placed a layout change's panes, not before the commit (``passWithChange()``).
    var passesWithChange = false
    private lazy var client = FrameClient(owner: "Terminal.framePresenter", isAnimation: false, scheduler: { [weak self] in
        self?.window.map(FrameScheduler.forWindow) ?? .app
    }) { [weak self] _ in
        self?.tick() ?? false
    }

    private init(window: NSWindow) {
        self.window = window
    }

    private static var associationKey: UInt8 = 0

    /// `window`'s presenter, made on first use and kept by the window.
    static func forWindow(_ window: NSWindow) -> TerminalFramePresenter {
        if let presenter = objc_getAssociatedObject(window, &associationKey) as? TerminalFramePresenter { return presenter }
        let presenter = TerminalFramePresenter(window: window)
        objc_setAssociatedObject(window, &associationKey, presenter, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return presenter
    }

    /// The current refresh: the count of this presenter's display refreshes (diagnostics and tests).
    var currentEpoch: UInt64 { epoch }

    /// `view` asked Ghostty for a frame at a new size: the next commits present it with its bounds, or keep both until
    /// Ghostty drew it. Nothing else is waited for: not the program's redraw at the new grid.
    func request(_ view: TerminalSurfaceView) {
        let id = ObjectIdentifier(view)
        requests[id] = Request(view: view, epoch: epoch)
        watched[id] = nil
        requestedSincePass = true
        armPass()
        client.activate()
    }

    /// `view`'s shown size changed outside a present: its commit is reported once its layer shows the host size.
    func watch(_ view: TerminalSurfaceView) {
        let id = ObjectIdentifier(view)
        guard requests[id] == nil else { return }
        watched[id] = Watch(view: view)
        client.activate()
    }

    /// `view`'s spring gives it a new size at the next refresh: the size goes to Ghostty after this turn's pass, once this
    /// refresh's frame is presented (``TerminalSurfaceView/applyAhead(unshown:)``).
    func drawAhead(_ view: TerminalSurfaceView) {
        aheads[ObjectIdentifier(view)] = Request(view: view, epoch: epoch)
        armPass()
        client.activate()
    }

    /// `view` stops owning its frame through this window (another window, hidden).
    func cancel(_ view: TerminalSurfaceView) {
        let id = ObjectIdentifier(view)
        requests[id] = nil
        aheads[id] = nil
        watched[id] = nil
        commits[id] = nil
        view.flushRevealRedraws()
    }

    /// Whether `view` waits for a present here.
    func isWaiting(_ view: TerminalSurfaceView) -> Bool { requests[ObjectIdentifier(view)] != nil }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Tests: called in the pass right after a request's frame became the layer's contents (under nothing: after the lock
    /// span), before this turn's sizes drawn ahead go to Ghostty. What Ghostty drew last is the frame just presented then.
    var presentedHook: ((TerminalSurfaceView) -> Void)?

    /// Tests: called in the pass just before it tries to present a request's frame, with what Ghostty said of it
    /// (READY_PROGRAM: drawn after the program's output at its grid; READY: the size only).
    var presentingHook: ((TerminalSurfaceView, ghostty_host_frame_e) -> Void)?

    /// What this presenter holds for `view` (`debug.motion` trace): "request" (a size waits for its frame), "watch"
    /// (its shown size changed outside a present), "commit" (its commit is reported at the next refresh), or "-".
    func debugState(of view: TerminalSurfaceView) -> String {
        let id = ObjectIdentifier(view)
        if requests[id] != nil { return "request" }
        if watched[id] != nil { return "watch" }
        if commits[id] != nil { return "commit" }
        return "-"
    }
    #endif

    // MARK: Frames

    /// One refresh: the commits of earlier passes are done (``commits``; one that landed before its commit, in
    /// ``passWithChange()``, once that commit's pass came), and watched terminals are read.
    private func tick() -> Bool {
        epoch &+= 1
        for (id, done) in commits where !done.beforeItsCommit {
            done.view?.hostFrameCommitted()
            commits[id] = nil
        }
        // A grid-report window ends at this refresh: its newest grid goes (its timer is the backstop).
        for (id, reports) in gridReports where reports.coalescer?.frameTicked() != true {
            gridReports[id] = nil
        }
        for (id, watch) in watched {
            guard let view = watch.view else {
                watched[id] = nil
                continue
            }
            switch view.hostFrame(present: false) {
            case GHOSTTY_HOST_FRAME_SHOWN:
                watched[id] = nil
                commits[id] = watch
            case GHOSTTY_HOST_FRAME_HIDDEN:
                // Shown again, it is watched again (``TerminalSurfaceView/updateOcclusion()``).
                watched[id] = nil
            case GHOSTTY_HOST_FRAME_READY where view.frameOwnership.ahead == nil,
                 GHOSTTY_HOST_FRAME_READY_PROGRAM where view.frameOwnership.ahead == nil:
                // Its bounds already have the host size (they were given without a present): the frame fits them. Not a
                // frame drawn ahead: it waits for the bounds of its refresh.
                CATransaction.lock()
                _ = view.hostFrame(present: true)
                CATransaction.unlock()
            default:
                var next = watch
                next.ticks += 1
                watched[id] = next.ticks > Self.watchLimit ? nil : next
            }
        }
        return !requests.isEmpty || !watched.isEmpty || !commits.isEmpty || !aheads.isEmpty || !gridReports.isEmpty
    }

    /// Installs the pass before each commit while a request waits. An observer never wakes the run loop: the
    /// display link's ticks (``client``) bring a turn, and its commit, each refresh.
    private func armPass() {
        guard passObserver == nil else { return }
        passObserver = MainRunLoopObserver(activities: [.beforeWaiting, .exit], order: Self.passOrder) { [weak self] _ in
            self?.pass()
        }
    }

    /// Before this turn's commit: each waiting terminal shows its frame at the new size with its new bounds, or keeps
    /// both. It never waits; a terminal that lands short asks for its newest size here (a grid report, as any size).
    func pass() { // perf-hot: 1ms motion-frame
        let early = passesWithChange
        requestedSincePass = false
        // This turn's commit follows this pass: the frames that landed in its placing step are in it.
        if !early { for (id, done) in commits where done.beforeItsCommit { commits[id]?.beforeItsCommit = false } }
        guard !requests.isEmpty || !aheads.isEmpty else {
            if !early { passObserver = nil }
            return
        }
        defer { if !early { applyAheads() } }
        let started = ContinuousClock.now
        if early { stats.changePasses += 1 } else { stats.passes += 1 }
        // A group (the requests of one refresh) waits for its slowest member while it is younger than `groupTicks`.
        var waitingGroups: [UInt64] = []
        for (_, request) in requests where !waitingGroups.contains(request.epoch) {
            guard let view = request.view else { continue }
            let state = view.hostFrame(present: false)
            if !Self.isReady(state) { waitingGroups.append(request.epoch) }
        }
        for (id, request) in requests {
            guard let view = request.view else {
                requests[id] = nil
                continue
            }
            let age = epoch &- request.epoch
            let state = view.hostFrame(present: false)
            // The placing step's pass shows what is drawn and leaves the rest, uncounted, to the turn's pass.
            if early, !Self.isReady(state) || (waitingGroups.contains(request.epoch) && age < Self.groupTicks) { continue }
            if waitingGroups.contains(request.epoch), age < Self.groupTicks {
                if Self.isReady(state) { stats.groupWaits += 1 }
                continue
            }
            // A zoom over a program that clears its primary screen at each new grid: its last picture stays for its
            // repaint, for a bounded time.
            if Self.keepsForRepaint(state, of: view, age: age) {
                stats.repaintKeeps += 1
                continue
            }
            #if DEBUG || CMUX_BENCH_HOOKS
            presentingHook?(view, state)
            // What this present shows, read before it lands: the size, and the grid that still waits for its refresh.
            let showing = (size: view.frameOwnership.inFlight, waiting: view.gridReports.coalescer.pending?.grid)
            #endif
            // Ghostty's call-site rule: the present and the new bounds under the Core Animation lock, so no off-main
            // commit of another terminal can ship this one's new frame with its old bounds in between.
            CATransaction.lock()
            let shown = view.hostFrame(present: true)
            let presented = shown == GHOSTTY_HOST_FRAME_PRESENTED || shown == GHOSTTY_HOST_FRAME_SHOWN
            // Cleared before the frame changes: a request the new frame makes for this view stays.
            if presented { requests[id] = nil }
            let followUp = presented ? view.landRequestedFrame() : false
            CATransaction.unlock()
            if presented {
                stats.presented += 1
                #if DEBUG || CMUX_BENCH_HOOKS
                view.frameOwnership.gridTrace.showed(showing.size, waiting: showing.waiting)
                presentedHook?(view)
                #endif
                landed(view, id: id, watch: false, followUp: followUp)
                continue
            }
            switch shown {
            case GHOSTTY_HOST_FRAME_NONE, GHOSTTY_HOST_FRAME_HIDDEN:
                // Nothing to keep: the bounds go now; a frame that comes later fits them.
                land(view, id: id, watch: shown == GHOSTTY_HOST_FRAME_NONE)
            default:
                // Kept: its bounds and its frame stay as they are (never the bounds alone: that stretches the frame).
                stats.keeps += 1
                if age > Self.longKeepTicks { stats.longKeeps += 1 }
            }
        }
        if !early, requests.isEmpty, aheads.isEmpty { passObserver = nil }
        stats.longestPass = max(stats.longestPass, started.duration(to: .now))
    }

    /// After the pass: each spring's next size goes to Ghostty (a key resize's with its grid), so its frame is drawn during the refresh.
    private func applyAheads() { // perf-hot: 1ms motion-frame
        guard !aheads.isEmpty else { return }
        for (id, ahead) in aheads {
            guard let view = ahead.view, view.frameOwnership.pendingAhead != nil else {
                aheads[id] = nil
                continue
            }
            // Its frame of this refresh still waits: the next size goes once that frame lands (a newer one wanted at it
            // would drop the frame).
            guard view.frameOwnership.inFlight == nil else { continue }
            // Nothing of it shows yet: Ghostty shows a first frame itself, at the size it has then. The size goes once
            // that frame shows (the commit after this pass, usually), never before it.
            let unshown = view.showsNoFrame
            if unshown, ahead.firstFrameWaits < Self.firstFramePasses {
                aheads[id]?.firstFrameWaits += 1
                stats.firstFrameWaits += 1
                continue
            }
            aheads[id] = nil
            view.applyAhead(unshown: unshown)
            if view.frameOwnership.ahead != nil { stats.drawnAhead += 1 }
        }
        if requests.isEmpty, aheads.isEmpty { passObserver = nil }
    }

    /// The view takes the size its shown frame has; one that wants another size since asks for it now (a new
    /// request, presented from the next turn).
    private func land(_ view: TerminalSurfaceView, id: ObjectIdentifier, watch: Bool) {
        requests[id] = nil
        landed(view, id: id, watch: watch, followUp: view.landRequestedFrame())
    }

    private func landed(_ view: TerminalSurfaceView, id: ObjectIdentifier, watch: Bool, followUp: Bool) {
        // A request the landing made for this view owns it; it is not watched beside it.
        if watch, requests[id] == nil { watched[id] = Watch(view: view) } else if !watch {
            commits[id] = Watch(view: view, beforeItsCommit: passesWithChange)
        }
        // Outside the lock span: what follows the new size and reads Ghostty under the terminal's lock.
        view.frameDidLand()
        // A frame that landed late in a spring: the size drawn ahead for the next refresh goes after this pass
        // (``applyAheads()``), not the size wanted now, whose frame could only show a refresh late, and so on for every
        // later frame (review of 5840aea3a603, P1 #1). The next refresh's layout takes the size drawn ahead.
        if followUp, !view.drawsAheadAfterLanding { view.requestWantedFrame() }
    }

    private static func isReady(_ state: ghostty_host_frame_e) -> Bool {
        state == GHOSTTY_HOST_FRAME_READY || state == GHOSTTY_HOST_FRAME_READY_PROGRAM || state == GHOSTTY_HOST_FRAME_SHOWN
            || state == GHOSTTY_HOST_FRAME_NONE || state == GHOSTTY_HOST_FRAME_HIDDEN
    }
}

extension TerminalFramePresenter: TerminalGridReportTicks {
    /// `coalescer`'s window ends at the next refresh (RESIZE P0 6); it is ticked each refresh until a refresh finds
    /// nothing waiting, which also clears the refresh its last send spent (RESIZE P0 7).
    func tickGridReports(_ coalescer: TerminalGridReportCoalescer) {
        gridReports[ObjectIdentifier(coalescer)] = GridReports(coalescer: coalescer)
        client.activate()
    }
}

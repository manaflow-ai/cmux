public import AppKit
import CmuxNextPages
import CmuxNextWakeups

/// Display frames for ``AgentPaneFramePacer`` (the window's ``FrameScheduler``; a fake in tests).
@MainActor public protocol AgentPaneFrameTicks: AnyObject {
    /// Called once per display frame while active.
    var onTick: (@MainActor () -> Void)? { get set }
    func activate()
    func deactivate()
}

/// The one-shot fallback deadline of ``AgentPaneFramePacer`` (a ``DemandTimer``; a fake in tests).
@MainActor public protocol AgentPaneFallbackDeadline: AnyObject {
    func schedule(after delay: Duration, _ action: @escaping @MainActor @Sendable () -> Void)
    func cancel()
}

/// Paces the transport's pushes to the page with no added latency when idle:
/// - No bridge call in flight: deliver at once, on the turn the frames arrived.
/// - A call in flight (until the page has run it): new frames wait and go together in the next
///   call, at most 512 frames each (``AgentPaneTransport/Limits``).
/// - Under load (a call finished less than one display frame after the previous one began): wait
///   for the next display frame, so a burst is at most one call per frame.
/// - The display link does not fire (an occluded or hidden window): after ``fallbackDelay`` the
///   frames go at once, and until a frame ticks again a later call goes on the next turn, or under
///   sustained load (this delivery and the one before found frames waiting within one frame
///   interval) one frame interval after the previous call began, on the fallback deadline. So
///   streaming and notifications keep arriving, one busy moment adds no wait, and a burst is still
///   at most one call per frame interval.
/// - A pane nobody can see (out of a window, hidden, or in a covered or minimized window): its
///   frames wait, and its page gets no call, until it shows (``visibilityChanged()``), or the frames
///   are ones the page waits on (``schedule(urgent:_:)``: a reply to its request, a turn's end, the
///   close, or a backlog the page waits on; a hidden page's stream is left out by its socket,
///   ``AcpmuxPaneSocket/setHidden(_:)``). Each call woke the hidden page's web process: a streaming chat behind another tab
///   took 148 calls and 109 web-process sleep and wake cycles in two minutes (2026-10-21). Frames
///   the page waits on go at most every ``hiddenInterval``, on the fallback deadline. Twenty mostly
///   hidden chats each streaming a call per frame interval kept the main thread busy until the app
///   beachballed (2026-10-20). A reply to the page's own request (``schedule(urgent:answers:_:)``)
///   skips that interval and is paced like a visible pane's frames: its page is awake, and a chat
///   opening while nobody saw it waited 250 ms for each read.
@MainActor public final class AgentPaneFramePacer: AgentPaneTransportPacer {
    /// One display frame at the slowest rate the pacer assumes.
    public static let frameInterval: TimeInterval = 1.0 / 120
    /// Longest wait for a display frame before the pacer treats the link as stalled.
    public static let fallbackDelay: Duration = .milliseconds(20)
    /// Shortest time between two calls to a pane nobody can see.
    public static let hiddenInterval: TimeInterval = 0.25

    private let frames: any AgentPaneFrameTicks
    private let fallback: any AgentPaneFallbackDeadline
    private let now: @MainActor () -> TimeInterval
    private let nextTurn: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void
    private let isHidden: @MainActor () -> Bool
    /// Whether the pane's page itself is hidden (``pageHidden(_:)``): its socket then leaves the chat's stream out.
    private let streamHidden: @MainActor () -> Bool
    private var flush: (@MainActor @Sendable () -> AgentPaneFlush)?
    /// Frames arrived, or a capped flush left some, since the last call began.
    private var pending = false
    private(set) var inFlight = false
    private(set) var waitingForFrame = false
    /// The display link missed its frame; deliver on the next turn until it ticks again.
    private(set) var linkStalled = false
    private var nextTurnScheduled = false
    /// Stalled link under sustained load: the next call waits out the frame interval on the deadline.
    private(set) var waitingForInterval = false
    /// A hidden pane's next call waits out ``hiddenInterval`` on the deadline.
    private(set) var waitingWhileHidden = false
    /// A hidden pane's frames wait for it to show, or for frames its page waits on.
    private(set) var held = false
    /// The waiting frames include ones the page waits on (``schedule(urgent:_:)``) or a backlog.
    private var urgent = false
    /// The waiting frames include a reply to the page's own request: no hidden interval.
    private var answers = false
    /// The pane's ``AgentPaneVisibilityProbe``.
    private var probe: NSView?
    /// The last delivery found frames waiting within one frame interval of its call's start.
    private var loadedBefore = false
    private var lastCall: TimeInterval = -.infinity
    /// Calls made (tests).
    private(set) var calls = 0
    /// Told how much of the pane anyone can see, on each change its probe sees (``AgentPaneTransport/pageSight``).
    public var onSightChange: (@MainActor (_ sight: AgentPaneSight) -> Void)?
    /// What ``onSightChange`` was last told; nil before the first report.
    private var reportedSight: AgentPaneSight?
    /// Cache `isHidden` / `streamHidden` when driven by `AgentPaneVisibilityProbe` (`init(view:)`),
    /// invalidated on discrete visibility events (`visibilityChanged()`, `reportSight()`, `stop()`).
    private var cachesVisibility = false
    private var cachedSight: AgentPaneSight?
    /// Whether `fallback` currently holds a live `waitingForFrame` deadline (mirrors `FrameScheduler.armStall`).
    private var frameFallbackArmed = false
    /// Whether a display tick arrived since the current `waitingForFrame` deadline was scheduled.
    private var tickedSinceFallbackArmed = false
    /// When the current `waitingForFrame` wait began (`now()` scale).
    private var frameWaitStartedAt: TimeInterval = -.infinity
    /// Monotonic token so a late `missedFrame()` from a superseded timer is ignored.
    private var frameFallbackGeneration: UInt64 = 0
    private static let fallbackDelaySeconds: TimeInterval = Double(fallbackDelay.components.seconds)
        + Double(fallbackDelay.components.attoseconds) / 1e18
    /// Half a millisecond of slack: a timer that fires on its deadline is not early by float rounding.
    private static let fallbackSlack: TimeInterval = 0.0005

    public init(frames: any AgentPaneFrameTicks, fallback: any AgentPaneFallbackDeadline,
                now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                nextTurn: @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void = { work in
                    // task-owner: one next-turn delivery; the pacer runs it once, on the main actor
                    Task { @MainActor in work() }
                },
                isHidden: @escaping @MainActor () -> Bool = { false },
                streamHidden: (@MainActor () -> Bool)? = nil) {
        self.frames = frames
        self.fallback = fallback
        self.now = now
        self.nextTurn = nextTurn
        self.isHidden = isHidden
        self.streamHidden = streamHidden ?? isHidden
        frames.onTick = { [weak self] in self?.ticked() }
    }

    /// The pacer of a pane: its window's display frames, a ``DemandTimer`` fallback.
    public convenience init(view: NSView) {
        self.init(frames: AgentPaneWindowFrames(view: view), fallback: AgentPaneDemandDeadline(),
                  isHidden: { [weak view] in view.map(Self.nobodySees) ?? true },
                  streamHidden: { [weak view] in view.map(Self.pageHidden) ?? true })
        cachesVisibility = true
        let probe = AgentPaneVisibilityProbe(frame: .zero)
        probe.onChange = { [weak self] in self?.visibilityChanged() }
        view.addSubview(probe)
        self.probe = probe
    }

    /// Whether `view`'s page is hidden to its own document: out of a window, hidden, or its window minimized, not
    /// shown or on another Space, or parked off screen (``parkedAway(_:)``). A covered window's pages stay visible to
    /// the document (``ChromiumPageWindowVisibility``), and such a page checks that its stream flows (direct.ts
    /// `quietCheck`), so its stream must still come: only a page that knows it is hidden goes without it. A parked
    /// page is told by the host instead: the first record left out comes as the `host_hidden` start marker, and the
    /// page's stall checks stand down on it (direct.ts `hostHidden`).
    static func pageHidden(_ view: NSView) -> Bool {
        guard let window = view.window else { return true }
        return view.isHiddenOrHasHiddenAncestor || window.isMiniaturized || !window.isVisible || !window.isOnActiveSpace
            || parkedAway(view)
    }

    /// Whether nobody can see `view`: out of a window, hidden, its window covered or minimized, or parked off screen
    /// (``parkedAway(_:)``).
    static func nobodySees(_ view: NSView) -> Bool {
        guard let window = view.window else { return true }
        return view.isHiddenOrHasHiddenAncestor || !window.occlusionState.contains(.visible) || parkedAway(view)
    }

    /// Whether `view` waits off screen in its window, drawn but shown to nobody: a chat whose pane switched away
    /// (``AgentPageDrawnParking``), a closed chat kept for Reopen (``AgentPageRetirer``), the New Tab spare. Such a
    /// page is in a window, not hidden, and its window is in sight, so it read as seen and got its chat's whole
    /// stream and every other chat's row on the renderer's one JavaScript thread (Leo: "Why should non visible thing
    /// even affect the renderer thread anyways?"). A page drawing its first frame before it shows
    /// (``AgentPaneView/paintParkingID``) is about to be seen and keeps its stream.
    static func parkedAway(_ view: NSView) -> Bool {
        if (view as? AgentPaneView)?.page?.isDrawnAway == true { return true }
        var ancestor = view.superview
        while let current = ancestor {
            if current is PageOffscreenParking { return current.identifier != AgentPaneView.paintParkingID }
            ancestor = current.superview
        }
        return false
    }

    public func schedule(_ flush: @escaping @MainActor @Sendable () -> AgentPaneFlush) {
        schedule(urgent: false, flush)
    }

    public func schedule(urgent: Bool, _ flush: @escaping @MainActor @Sendable () -> AgentPaneFlush) {
        schedule(urgent: urgent, answers: false, flush)
    }

    public func schedule(urgent: Bool, answers: Bool, _ flush: @escaping @MainActor @Sendable () -> AgentPaneFlush) {
        self.flush = flush
        self.answers = self.answers || answers
        pending = true
        // Frames the page waits on stay waiting until a call takes them.
        self.urgent = self.urgent || urgent
        // Only frames the page waits on reach a held pacer (the socket wakes it for no others);
        // the rest go when the pane shows (``visibilityChanged()``).
        if held {
            guard urgent else { return }
            held = false
        }
        // A reply cuts a running hidden wait short.
        if answers, waitingWhileHidden {
            waitingWhileHidden = false
            cancelFallback()
        }
        guard !inFlight, !waitingForFrame, !waitingForInterval, !nextTurnScheduled, !waitingWhileHidden else { return }
        call()
    }

    public func delivered() {
        inFlight = false
        guard pending else { loadedBefore = false; if frameFallbackArmed { cancelFallback() }; return }
        let current = now()
        let since = current - lastCall + 1e-6 // a microsecond of rounding is a full frame
        let loaded = since < Self.frameInterval
        let sustained = loaded && loadedBefore
        loadedBefore = loaded
        if linkStalled, !sustained {
            scheduleNextTurn()
        } else if linkStalled {
            waitingForInterval = true
            scheduleFallback(after: .nanoseconds(Int64((Self.frameInterval - since) * 1e9))) { [weak self] in self?.intervalPassed() }
        } else if since >= Self.frameInterval {
            call()
        } else {
            waitingForFrame = true
            frames.activate()
            armFrameFallback(at: current)
        }
    }

    public func reset() {
        linkStalled = false
        flush = nil
        pending = false
        inFlight = false
        waitingForFrame = false
        nextTurnScheduled = false
        waitingForInterval = false
        waitingWhileHidden = false
        held = false
        urgent = false
        answers = false
        loadedBefore = false
        cancelFallback()
        frames.deactivate()
    }

    /// The pacer's state for `debug.agent_pane pacer`: a pane whose page stopped hearing acpmux
    /// shows here whether its frames are held, in flight or waiting.
    public var debugState: [String: Bool] {
        ["held": held, "inFlight": inFlight, "pending": pending, "urgent": urgent, "hidden": currentUnseen(),
         "waitingForFrame": waitingForFrame, "waitingForInterval": waitingForInterval,
         "waitingWhileHidden": waitingWhileHidden, "linkStalled": linkStalled, "nextTurnScheduled": nextTurnScheduled]
    }

    /// Stops pacing (the pane closed).
    public func stop() {
        reset()
        cachedSight = nil
        probe?.removeFromSuperview()
        probe = nil
    }

    /// Tells ``onSightChange`` how much of the pane anyone can see now, when that changed.
    public func reportSight() {
        _ = refreshSight()
    }

    /// The pane may have come into sight: frames held while it was hidden go now.
    func visibilityChanged() {
        let sight = refreshSight()
        guard held || waitingWhileHidden, !sight.unseen else { return }
        held = false
        if waitingWhileHidden {
            waitingWhileHidden = false
            cancelFallback()
        }
        call()
    }

    @discardableResult
    private func refreshSight() -> AgentPaneSight {
        let sight = AgentPaneSight(unseen: isHidden(), hidden: streamHidden())
        if cachesVisibility { cachedSight = sight }
        if sight != reportedSight {
            reportedSight = sight
            onSightChange?(sight)
        }
        return sight
    }

    private func currentUnseen() -> Bool {
        guard cachesVisibility else { return isHidden() }
        if let cachedSight { return cachedSight.unseen }
        let sight = AgentPaneSight(unseen: isHidden(), hidden: streamHidden())
        cachedSight = sight
        return sight.unseen
    }

    private func cancelFallback() {
        frameFallbackArmed = false
        tickedSinceFallbackArmed = false
        frameFallbackGeneration &+= 1
        fallback.cancel()
    }

    private func scheduleFallback(after delay: Duration, _ action: @escaping @MainActor @Sendable () -> Void) {
        frameFallbackArmed = false
        tickedSinceFallbackArmed = false
        frameFallbackGeneration &+= 1
        fallback.schedule(after: delay, action)
    }

    private func armFrameFallback(at current: TimeInterval) {
        frameWaitStartedAt = current
        guard !frameFallbackArmed else { return }
        frameFallbackArmed = true
        tickedSinceFallbackArmed = false
        frameFallbackGeneration &+= 1
        let generation = frameFallbackGeneration
        fallback.schedule(after: Self.fallbackDelay) { [weak self] in self?.missedFrame(generation: generation) }
    }

    private func call() {
        guard let flush, pending else { return }
        // Every path here has the deadline free: none of the waits that use it is on.
        if currentUnseen() {
            guard urgent else {
                held = true
                if frameFallbackArmed { cancelFallback() }
                return
            }
            let wait = Self.hiddenInterval - (now() - lastCall)
            if wait > 0.001, !answers {
                waitingWhileHidden = true
                scheduleFallback(after: .nanoseconds(Int64(wait * 1e9))) { [weak self] in self?.hiddenIntervalPassed() }
                return
            }
        }
        // A late `delivered()` can take a hidden wait's deadline; the flag goes with this call.
        waitingWhileHidden = false
        pending = false
        urgent = false
        answers = false
        inFlight = true
        lastCall = now()
        let result = flush()
        if result.delivered { calls += 1 } else { inFlight = false }
        // A capped flush leaves frames: they go when this call is done, or next turn without one.
        // A hidden pane gets them only when its page waits on one of them (``AgentPaneFlush/moreWaits``).
        if result.more {
            pending = true
            urgent = result.moreWaits
            if !inFlight { scheduleNextTurn() }
        } else if !inFlight, frameFallbackArmed {
            cancelFallback()
        }
    }

    private func ticked() {
        linkStalled = false
        if waitingForInterval {
            waitingForInterval = false
            cancelFallback()
            frames.deactivate()
            return call()
        }
        guard waitingForFrame else {
            if frameFallbackArmed { cancelFallback() }
            frames.deactivate()
            return
        }
        waitingForFrame = false
        if frameFallbackArmed { tickedSinceFallbackArmed = true }
        call()
    }

    private func hiddenIntervalPassed() {
        guard waitingWhileHidden else { return }
        waitingWhileHidden = false
        call()
    }

    private func intervalPassed() {
        guard waitingForInterval else { return }
        waitingForInterval = false
        call()
    }

    private func missedFrame(generation: UInt64) {
        guard frameFallbackArmed, frameFallbackGeneration == generation else { return }
        frameFallbackArmed = false
        let tickedSince = tickedSinceFallbackArmed
        tickedSinceFallbackArmed = false
        guard waitingForFrame else { return }
        if tickedSince {
            let elapsed = now() - frameWaitStartedAt
            let remaining = min(Self.fallbackDelaySeconds - elapsed, Self.fallbackDelaySeconds)
            if remaining > Self.fallbackSlack {
                frameFallbackArmed = true
                frameFallbackGeneration &+= 1
                let next = frameFallbackGeneration
                fallback.schedule(after: .nanoseconds(Int64(remaining * 1e9))) { [weak self] in self?.missedFrame(generation: next) }
                return
            }
        }
        waitingForFrame = false
        linkStalled = true
        call()
    }

    private func scheduleNextTurn() {
        guard !nextTurnScheduled else { return }
        nextTurnScheduled = true
        // Keep the link asked for frames, so a window that shows again leaves the fallback.
        frames.activate()
        nextTurn { [weak self] in
            guard let self else { return }
            self.nextTurnScheduled = false
            if !self.inFlight { self.call() }
        }
    }
}

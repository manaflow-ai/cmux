public import AppKit
public import QuartzCore
import CmuxNextCompat

/// What a scheduler needs from a display link (a fake in tests).
@MainActor
public protocol FrameLink: AnyObject {
    var isPaused: Bool { get set }
    func invalidate()
}

extension CADisplayLink: FrameLink {}

/// The one display link of a window (architecture.md 3 and 5): it runs only
/// while at least one ``FrameClient`` is active and pauses when the last one
/// goes idle, so an idle window has no frame wakeups (a paused link delivers
/// no callbacks). The paused link stays and the next client resumes it
/// (Chrome's begin-frame source: paused while idle, never torn down per
/// burst): a link made in an input turn had its first frame off the vsync
/// grid, and a key press after a rest missed a refresh (RESIZE P0 3). The
/// link goes only with the window (``invalidate()``), on a stall rebuild,
/// and, for a screen scheduler, when the main screen changes.
///
/// Every animation, drag autoscroll, resize settle and per-frame batch in
/// CmuxNext is a client of its window's scheduler; window-less frame work
/// uses ``app``, bound to the main screen. Budgeted batches (the daemon store
/// drain, the control work queue) tick on the app's one ``MainWorkScheduler``,
/// the only scheduler that holds a ``MainFrameBudget``. No other code may
/// create a display link (`scripts/cmux-next/check-concurrency.sh`).
///
/// A display link stops firing while the displays sleep, when its screen
/// goes away, and for some occluded windows, yet clients such as the daemon
/// mirror must keep moving. So while any client is active a one-shot stall
/// deadline runs: when no frame came in time the clients tick anyway, and
/// after repeated stalls the link is rebuilt. Frames do not touch the
/// deadline (a new timer task per frame cost two cooperative-pool wakes a
/// frame): when it fires after a frame came, it is armed again for the rest
/// of the timeout from that frame, about ten arms a second while ticking.
@MainActor
public final class FrameScheduler: NSObject {
    public typealias LinkFactory = @MainActor (FrameScheduler) -> (any FrameLink)?

    /// Longest wait for a frame while clients are active.
    public static let stallTimeout: Duration = .milliseconds(100)
    /// Consecutive stalls after which the link is replaced.
    public static let stallsBeforeRebuild = 3
    /// The most motion one frame shows (``FrameTick/frameElapsed``): the stall deadline, also cmux-motion's step cap
    /// (`MAX_FRAME`). While the main thread runs, a frame comes at least this often (a stall ticks the clients), so a
    /// longer gap is a hang: the motion pauses for the rest of it, it does not jump.
    public static let catchUpLimit = Double(stallTimeout.components.seconds) + Double(stallTimeout.components.attoseconds) / 1e18

    /// The scheduler for window-less frame work, on the main screen (no budget: budgeted batches
    /// tick on the injected ``MainWorkScheduler``).
    public static let app = FrameScheduler(name: "app", host: .screen, budget: nil)

    private static var windows: [ObjectIdentifier: WeakScheduler] = [:]

    /// `window`'s scheduler, created on first use and dropped with the window.
    public static func forWindow(_ window: NSWindow) -> FrameScheduler {
        watchSight()
        let key = ObjectIdentifier(window)
        if let scheduler = windows[key]?.value, scheduler.window === window { return scheduler }
        windows = windows.filter { $0.value.value?.window != nil }
        let scheduler = FrameScheduler(name: "window \(window.windowNumber)", host: .window(window), budget: nil)
        windows[key] = WeakScheduler(value: scheduler)
        // The window keeps its scheduler alive.
        objc_setAssociatedObject(window, &FrameScheduler.associationKey, scheduler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // A display link lives until it is invalidated: it ends when the window closes.
        scheduler.closeObserver = MainActorObservation(NSWindow.willCloseNotification, object: window) { [weak scheduler] in
            scheduler?.invalidate()
        }
        return scheduler
    }

    /// The scheduler of `view`'s window, or ``app`` while it has none.
    public static func forView(_ view: NSView) -> FrameScheduler {
        view.window.map(forWindow) ?? app
    }

    /// Every live scheduler (debug.wakeups).
    public static var all: [FrameScheduler] {
        [app] + windows.values.compactMap(\.value)
    }

    static var associationKey: UInt8 = 0

    enum Host {
        case screen
        case window(NSWindow)
    }

    public let name: String
    public private(set) weak var window: NSWindow?
    /// One-shot work per owner after the next link frame has ticked every client (`afterNextFrame`).
    private var afterFrame: [ObjectIdentifier: @MainActor () -> Void] = [:]
    private let isScreenHost: Bool
    private(set) var clients: [ObjectIdentifier: FrameClient] = [:]
    /// The budgeted clients, the one that ran least recently first: a class's budget goes to them
    /// in this order, and a client that ran moves to the back, so one saturating client never
    /// keeps the others of its class from ticking (round-robin).
    private var budgetedOrder: [ObjectIdentifier] = []
    private var link: (any FrameLink)? {
        didSet {
            // This scheduler may have the address of a freed one whose entry no sweep has reached yet: end
            // that link before the entry is replaced.
            let id = ObjectIdentifier(self)
            if let old = Self.app.keptLinks[id], old.scheduler == nil { old.link.invalidate() }
            Self.app.keptLinks[id] = link.map { KeptLink(scheduler: self, link: $0) }
            noteRunning()
        }
    }
    /// Every scheduler's link (only ``app``'s), so the link of a scheduler freed without ``invalidate()`` is
    /// invalidated by the next sweep (``sweepFreedLinks()``): the run loop retains a link until it is invalidated,
    /// and a paused link never ticks to see its scheduler gone.
    private var keptLinks: [ObjectIdentifier: KeptLink] = [:]
    /// The display a screen scheduler's link was made for: a paused link resumes only on the same main display.
    private var linkDisplay: CGDirectDisplayID?
    /// What ``onRunningChange`` last said.
    private var reportedRunning = false
    /// Told when the display link starts and stops ticking (the ``MainWorkScheduler``: its link's ticks own
    /// the budget's window, and render passes are timed only while it runs).
    var onRunningChange: (@MainActor (_ running: Bool) -> Void)?
    private let makeLinkOverride: LinkFactory?
    /// The main screen's display, asked on each client activation (`NSScreen.main` is a Window Server round trip), and
    /// whether the link goes when it changes: the real link, or a test's fake one with its own `mainDisplay`.
    private let mainDisplay: MainScreenDisplay, followsMainDisplay: Bool
    private let ledger: WakeupLedger
    private let stall: DemandTimer
    private var stalls = 0
    private var lastTimestamp: CFTimeInterval?
    /// The time the last frame showed (``FrameTick/targetTimestamp``).
    private var lastTarget: CFTimeInterval?
    private let mediaTime: @MainActor () -> CFTimeInterval
    /// The last link frame's timestamp (or the time the clients activated): where a stall starts.
    private var lastLinkFrame: CFTimeInterval = 0
    /// Times the stall timer was armed (each arm is one task and one cooperative-pool wake).
    public private(set) var stallTimerArms = 0
    /// The last frame stall seen (debug and tests).
    public private(set) var lastStall: FrameStall?
    private var closeObserver: MainActorObservation?
    /// The app's one window-occlusion observer (only ``app`` holds it; FrameScheduler+Sight).
    var sightObserver: MainActorObservation?
    /// Who follows each window's occlusion reports through that observer (only ``app``'s; FrameScheduler+Sight).
    var sightFollowers: [ObjectIdentifier: [ObjectIdentifier: SightFollower]] = [:]
    /// Frames delivered since creation (debug).
    public private(set) var frames: UInt64 = 0
    /// Display links made since creation (debug: a link that stays up through a backlog makes one per burst).
    public private(set) var linksMade: UInt64 = 0
    /// The budget its budgeted clients draw on: only a ``MainWorkScheduler``'s scheduler has one
    /// (and only that scheduler gets budgeted clients); nil for ``app`` and window schedulers.
    let budget: MainFrameBudget?

    init(name: String, host: Host, clock: any Clock<Duration> = ContinuousClock(), ledger: WakeupLedger = .shared,
         mediaTime: @escaping @MainActor () -> CFTimeInterval = { CACurrentMediaTime() },
         makeLink: LinkFactory? = nil, mainDisplay: MainScreenDisplay? = nil, budget: MainFrameBudget?) {
        self.budget = budget
        (self.mainDisplay, followsMainDisplay) = (mainDisplay ?? MainScreenDisplay(), makeLink == nil || mainDisplay != nil)
        self.mediaTime = mediaTime
        self.name = name
        switch host {
        case .screen: isScreenHost = true
        case .window(let window):
            isScreenHost = false
            self.window = window
        }
        self.ledger = ledger
        self.makeLinkOverride = makeLink
        stall = DemandTimer(owner: "FrameScheduler.stall", clock: clock, ledger: ledger)
        super.init()
    }

    /// A scheduler with a fake link (tests; budgeted work: ``MainWorkScheduler/testing(budget:clock:ledger:makeLink:)``).
    /// `clock` runs the stall timer; `mediaTime` stands in for `CACurrentMediaTime`, the timebase of frame timestamps.
    public static func testing(clock: any Clock<Duration> = ContinuousClock(), ledger: WakeupLedger = .shared,
                               mediaTime: @escaping @MainActor () -> CFTimeInterval = { CACurrentMediaTime() },
                               mainDisplay: MainScreenDisplay? = nil, makeLink: @escaping LinkFactory) -> FrameScheduler {
        FrameScheduler(name: "test", host: .screen, clock: clock, ledger: ledger, mediaTime: mediaTime, makeLink: makeLink, mainDisplay: mainDisplay, budget: nil)
    }

    /// Owners of the clients that are ticking now.
    public var activeClients: [String] {
        clients.values.filter(\.isActive).map(\.owner).sorted()
    }

    public var isRunning: Bool { link.map { !$0.isPaused } ?? false }

    /// A display link exists, running or paused (an idle scheduler keeps its paused link).
    public var hasLink: Bool { link != nil }

    /// Pauses or resumes the link and tells ``onRunningChange``.
    private func setLink(paused: Bool) {
        guard let link, link.isPaused != paused else { return }
        link.isPaused = paused
        noteRunning()
    }

    private func noteRunning() {
        let running = isRunning
        guard running != reportedRunning else { return }
        reportedRunning = running
        onRunningChange?(running)
    }

    // MARK: Clients

    func activate(_ client: FrameClient) {
        // A window out of sight gets no animation frames: the animation ends now (FrameScheduler+Sight).
        if client.isAnimation, isOutOfSight { return settle(client) }
        let id = ObjectIdentifier(client)
        clients[id] = client
        if client.workClass.isBudgeted, !budgetedOrder.contains(id) { budgetedOrder.append(id) }
        dropLinkOfAnotherScreen()
        guard let link = link ?? makeLink() else {
            // No screen (headless launch): tick once on the next run loop pass, not in a main-actor task, which a
            // nested run loop inside a main-queue job (a menu, a modal, a caller pumping the run loop) never runs.
            MainRunLoopBlock.perform { [weak self] in self?.frameDidFire(timestamp: nil) }
            return
        }
        if link.isPaused {
            (lastTimestamp, lastTarget) = (nil, nil)
            setLink(paused: false)
        }
        if !stall.isScheduled { lastLinkFrame = mediaTime() }
        armStall()
    }

    func deactivate(_ client: FrameClient) {
        drop(ObjectIdentifier(client))
        if clients.isEmpty { pause() }
    }

    func drop(_ id: ObjectIdentifier) {
        clients[id] = nil
        budgetedOrder.removeAll { $0 == id }
    }

    /// Pauses the link while idle (no frame callbacks) and keeps it: the next client resumes it on the
    /// display's next refresh, with no new link in its turn. The link's target is a weak ``LinkTarget``,
    /// so a kept link does not keep the scheduler alive. A window out of sight drops its link instead: it
    /// gets no animation frames, and a window is ordered out before it can be freed without a close.
    func pause() {
        if isOutOfSight {
            link?.invalidate()
            link = nil
        } else {
            setLink(paused: true)
        }
        (lastTimestamp, lastTarget) = (nil, nil)
        stall.cancel()
        stalls = 0
        Self.sweepFreedLinks()
    }

    /// Invalidates the links of schedulers that were freed without ``invalidate()``.
    static func sweepFreedLinks() {
        let freed = app.keptLinks.filter { $0.value.scheduler == nil }
        guard !freed.isEmpty else { return }
        for (key, entry) in freed {
            entry.link.invalidate()
            app.keptLinks[key] = nil
        }
    }

    /// Drops the link and every client (the window closed); each client's `dropped` runs once the scheduler is idle
    /// and must not activate a client on this window (its link would outlive the close).
    public func invalidate() {
        let dropped = Array(clients.values)
        for client in dropped { client.detach() }
        clients.removeAll()
        budgetedOrder.removeAll()
        stall.cancel()
        link?.invalidate()
        link = nil
        // A window shown again (Reopen Closed Window) keeps its scheduler: its next first frame is one refresh,
        // and its close observer stays, so its next close invalidates the link it made since.
        (lastTimestamp, lastTarget) = (nil, nil)
        for client in dropped { client.droppedNow?() }
    }

    // MARK: Frames

    /// A screen scheduler's paused link made for a screen that is no longer the main one goes before the
    /// next client resumes it (the next link follows the main screen and its refresh rate). A window's
    /// link follows its window across screens.
    private func dropLinkOfAnotherScreen() {
        guard isScreenHost, followsMainDisplay, let link, link.isPaused, linkDisplay != mainDisplay.id else { return }
        link.invalidate()
        self.link = nil
    }

    private func makeLink() -> (any FrameLink)? {
        // A freed scheduler's identifier can come back with this one: its link is invalidated before this one's entry.
        Self.sweepFreedLinks()
        let made: (any FrameLink)?
        if let makeLinkOverride {
            made = makeLinkOverride(self)
            if followsMainDisplay { linkDisplay = mainDisplay.id }
        } else if !isScreenHost, let window {
            // concurrency-allow: the sanctioned display link (one per window)
            let display = window.displayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick(_:)))
            display.preferredFrameRateRange = Self.motionRange
            display.add(to: .main, forMode: .common)
            made = display
        } else if let screen = mainDisplay.screen {
            // concurrency-allow: the sanctioned display link (window-less work)
            let display = screen.displayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick(_:)))
            display.preferredFrameRateRange = Self.motionRange
            display.add(to: .main, forMode: .common)
            linkDisplay = mainDisplay.id
            made = display
        } else {
            made = nil
        }
        if made != nil { linksMade += 1 }
        link = made
        return made
    }

    /// Springs step every display frame: 120 Hz on ProMotion (never below 80), the display's rate elsewhere.
    private static let motionRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    fileprivate func tick(_ link: CADisplayLink) {
        frameDidFire(timestamp: link.timestamp, refreshInterval: link.targetTimestamp - link.timestamp)
    }

    private func armStall(after delay: Duration = FrameScheduler.stallTimeout) {
        guard !stall.isScheduled else { return }
        stallTimerArms += 1
        stall.schedule(after: delay) { @MainActor [weak self] in self?.stallTimerFired() }
    }

    /// Half a millisecond of slack: a timer that fires on its deadline is not early by float rounding.
    private static let stallSlack: CFTimeInterval = 0.0005

    private func stallTimerFired() {
        guard !clients.isEmpty else { return }
        let sinceFrame = mediaTime() - lastLinkFrame
        let timeout = Double(Self.stallTimeout.components.seconds) + Double(Self.stallTimeout.components.attoseconds) / 1e18
        guard sinceFrame + Self.stallSlack >= timeout else {
            // A frame came since the timer was armed: wait out the rest of the timeout from it.
            armStall(after: .seconds(timeout - sinceFrame))
            return
        }
        frameStalled()
    }

    private func frameStalled() {
        stalls += 1
        if stalls >= Self.stallsBeforeRebuild {
            stalls = 0
            link?.invalidate()
            link = nil
        }
        lastStall = FrameStall(startedAt: lastLinkFrame, detectedAt: mediaTime())
        ledger.record("FrameScheduler.\(name)", reason: "stalled frame")
        deliver(timestamp: nil, refreshInterval: nil, stalled: true)
        guard !clients.isEmpty else { return pause() }
        if link == nil { _ = makeLink() }
        setLink(paused: false)
        armStall()
    }

    /// Runs `body` once, after the next link frame has ticked every client, still inside the display link's callback:
    /// on macOS's update cycle that is before the cycle flushes the main thread's transaction (AppKit
    /// `stepTransactionFlush` dispatches the display links, then flushes), so what `body` draws goes out with what the
    /// clients moved. One per `owner`: a later call replaces an earlier one not yet run.
    public func afterNextFrame(for owner: AnyObject, _ body: @escaping @MainActor () -> Void) {
        afterFrame[ObjectIdentifier(owner)] = body
    }

    /// One display frame (the link's tick; tests call it directly).
    public func frameDidFire(timestamp: CFTimeInterval? = nil, refreshInterval: Double? = nil) {
        lastLinkFrame = timestamp ?? mediaTime()
        stalls = 0
        deliver(timestamp: timestamp, refreshInterval: refreshInterval)
        if !afterFrame.isEmpty {
            let after = afterFrame
            afterFrame = [:]
            for body in after.values { body() }
        }
        if clients.isEmpty { pause() } else { armStall() }
    }

    private func deliver(timestamp: CFTimeInterval?, refreshInterval: Double?, stalled: Bool = false) { // perf-hot: 0.5ms frame-tick (every frame)
        frames &+= 1
        let now = timestamp ?? CACurrentMediaTime()
        // The first frame after the link was idle has no previous one: it steps by the display's own refresh
        // period (one frame of motion, as every frame after it), not 1/60 s, which put the first moving frame of
        // every animation from rest two refreshes along its curve at 120 Hz. A synthesized frame has none: 1/60.
        let interval = refreshInterval.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        let firstElapsed = interval ?? (1.0 / 60.0)
        let elapsed = lastTimestamp.map { now - $0 } ?? firstElapsed
        lastTimestamp = now
        // The time the frame shows (a synthesized one shows when it is made) and the motion to it from the time the
        // previous frame showed: a late frame catches up on the curve (FRAME OWNER S2), at most `catchUpLimit`.
        let target = timestamp.map { $0 + (interval ?? 0) } ?? mediaTime()
        let shown = min(max(lastTarget.map { target - $0 } ?? firstElapsed, 0), Self.catchUpLimit)
        // Never back: a link frame due before a synthesized one that ran late steps 0 and the motion stays on its curve.
        lastTarget = max(lastTarget ?? target, target)
        let tick = FrameTick(timestamp: now, elapsed: min(max(elapsed, 1.0 / 240.0), 1.0 / 30.0),
                             refreshInterval: refreshInterval, targetTimestamp: target, frameElapsed: shown)
        // Visible motion (not batch work) explains CPU use to the busy watchdog.
        if clients.values.contains(where: { $0.isActive && $0.isAnimation }) {
            ExpectedActivity.shared.note(.animationFrame)
        }
        // Clients activated during this frame tick next frame. Frame-locked clients first, every
        // frame; then (only on the scheduler that holds the budget) the budgeted batches in class
        // order, each only while its class may run (a held one stays active and ticks next frame:
        // input pending, or the class's budget spent).
        let ticking = clients.values.filter(\.isActive)
        let order = budgetedOrder
        budget?.beginFrame(timestamp: timestamp, refreshInterval: refreshInterval)
        let outOfSight = isOutOfSight
        for client in ticking where !client.workClass.isBudgeted && (!stalled || client.receivesStallTicks) {
            // A window that went out of sight between frames: its animations end, the rest tick.
            if outOfSight, client.isAnimation { end(client) } else { fire(client, tick) }
        }
        guard let budget else { return }
        for workClass in MainWorkClass.budgeted {
            for id in order {
                guard let client = clients[id], client.workClass == workClass, client.isActive,
                      !stalled || client.receivesStallTicks else { continue }
                guard budget.mayRun(workClass) else { break }
                fire(client, tick)
                // It ran: the clients of its class that did not get to run go first next frame.
                if clients[id] != nil {
                    budgetedOrder.removeAll { $0 == id }
                    budgetedOrder.append(id)
                }
            }
        }
    }

    /// Each client's frame work runs in its own autorelease pool: the main run loop pops its pool only before it waits,
    /// and under steady load (a frame every refresh, main-queue work always pending) it never waits, so what a frame's
    /// work autoreleased (a row map's Foundation JSON and path objects, about 4.8 KB per sidebar row) piled up frame
    /// after frame. The pool ends it with the client's work.
    private func fire(_ client: FrameClient, _ tick: FrameTick) {
        ledger.record(client.owner, reason: "frame")
        let keeps = autoreleasepool { client.fire(tick) }
        if !keeps { drop(ObjectIdentifier(client)) }
    }

    private struct WeakScheduler {
        weak var value: FrameScheduler?
    }

    private struct KeptLink {
        weak var scheduler: FrameScheduler?
        let link: any FrameLink
    }
}

/// A display link's target: a link retains its target until it is invalidated, and a scheduler keeps
/// its paused link while idle, so the link holds its scheduler only weakly (no link -> scheduler cycle).
@MainActor
private final class LinkTarget: NSObject {
    private weak var scheduler: FrameScheduler?

    init(_ scheduler: FrameScheduler) {
        self.scheduler = scheduler
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let scheduler else { return link.invalidate() }
        scheduler.tick(link)
    }
}

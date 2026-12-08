public import AppKit
import CmuxNextWakeups
import Observation
public import CmuxNextDesignTokens

/// Launch readiness, region by region. Every view draws from the first frame
/// with what it has (saved state first: the launch snapshot's sidebar and
/// splits, saved tab strips, terminal frames and pages), and nothing is
/// hidden or faded in while data arrives (Leo, 2026-11-27: "stop putting the
/// opaque thing from the start like it should just load fast look like as it
/// was asap ... all settings all layout all as soon as it comes"). A region's
/// readiness is still tracked: the real launch window swaps in over stage 0
/// at `whenContentReady`, and launch work waits on `whenReady`.
///
/// Producers call `markReady` where the data lands (the sidebar's first
/// rows, the first non-empty tab strip, the first terminal frame); a
/// launch that cannot produce a region (daemon unavailable) calls
/// `markAllReady`. A region whose data never arrives (no tabs, a pane
/// that never draws) is marked ready by the deadline, which the first `hold`
/// arms (a region made after the window: its own first hold): a missed
/// producer delays only the work waiting on it.
///
/// Call `markReady` where real data lands, not on an empty placeholder
/// model (unless nothing is coming before the first frame: a fresh
/// profile's sidebar has no saved rows to wait for).
/// The regions are app-wide and cover the first launch: once a region is
/// ready, windows opened later see it ready at once.
@MainActor
@Observable
public final class LaunchReveal {
    public static let shared = LaunchReveal()

    /// Regions whose data has arrived. Only grows.
    public private(set) var ready: Set<LaunchRegion> = []
    @ObservationIgnored private var held: [LaunchRegion: NSHashTable<NSView>] = [:]
    @ObservationIgnored private var waiters: [LaunchRegion: [@MainActor () -> Void]] = [:]
    /// Work that waits for a region to show content, saved or live (``whenDrawn(_:_:)``).
    @ObservationIgnored private var drawnWaiters: [LaunchRegion: [@MainActor () -> Void]] = [:]
    @ObservationIgnored private let deadlineTimer: DemandTimer
    /// The deadlines of regions made after the window (`LaunchRegion.hasOwnDeadline`).
    @ObservationIgnored private var ownDeadlines: [LaunchRegion: DemandTimer] = [:]
    @ObservationIgnored private let clock: any Clock<Duration>
    /// Regions shown by their deadline, not their data (the launch marks' `reveal.<region>.by_deadline`).
    @ObservationIgnored public private(set) var shownByDeadline: Set<LaunchRegion> = []
    @ObservationIgnored private let deadline: Duration
    /// The launch's first window frame (the app's `FirstFrameGate`), for a region's view that holds its
    /// own launch work until after it (``FirstFrameHold``). nil: no gate (tests), that work runs at once.
    @ObservationIgnored public var firstFrame: FirstFrameGate?
    /// The pending waits of ``whenReady(_:orAfter:_:)``, by timer; each leaves at its region's ready or its fire.
    @ObservationIgnored private var waits: [ObjectIdentifier: DemandTimer] = [:]
    /// Page views wait for the first window frame (``LaunchPageDeferral``); the app binds its gate.
    @ObservationIgnored public let pages = LaunchPageDeferral()

    /// - Parameter deadline: How long after the first `hold` every region
    ///   shows anyway.
    public init(clock: any Clock<Duration> = ContinuousClock(), deadline: Duration = .milliseconds(1500)) {
        deadlineTimer = DemandTimer(owner: "launch.reveal-deadline", clock: clock)
        self.clock = clock
        self.deadline = deadline
    }

    public func isReady(_ region: LaunchRegion) -> Bool { ready.contains(region) }

    /// Tracks `view` as drawing `region` until the region is ready (a no-op once it is). The view
    /// stays visible: this arms the region's deadline, it never hides the view.
    public func hold(_ view: NSView, until region: LaunchRegion) {
        guard !isReady(region) else { return }
        // NSHashTable is a class: insert the table first, since `add` through
        // a defaulted subscript would go to a temporary.
        let table = held[region] ?? NSHashTable<NSView>.weakObjects()
        held[region] = table
        // Held alone (the views held before it went away): a region with its own deadline waits from here.
        let alone = table.allObjects.allSatisfy { $0 === view }
        table.add(view)
        guard region.hasOwnDeadline else {
            deadlineTimer.scheduleIfIdle(after: deadline) { @MainActor [weak self] in
                for region in LaunchRegion.allCases where !region.hasOwnDeadline { self?.expire(region) }
            }
            return
        }
        let timer = ownDeadlines[region] ?? DemandTimer(owner: "launch.reveal-deadline.\(region.rawValue)", clock: clock)
        ownDeadlines[region] = timer
        if alone {
            timer.schedule(after: deadline) { @MainActor [weak self] in self?.expire(region) }
        } else {
            timer.scheduleIfIdle(after: deadline) { @MainActor [weak self] in self?.expire(region) }
        }
    }

    /// Runs `work` once `region` is ready (at once when it is).
    public func whenReady(_ region: LaunchRegion, _ work: @escaping @MainActor () -> Void) {
        if isReady(region) { work() } else { waiters[region, default: []].append(work) }
    }

    /// Runs `ready` once the sidebar, the tab strips and the panes all show their content: when the
    /// real launch window may swap in over stage 0 (LaunchShellContent.contentReady). The panes show it
    /// once each held one draws its saved frame (``release(_:)``), not only at the first live terminal frame:
    /// stage 0's image is those saved frames, so the swap lands on the same picture (startup-tti 2026-11-28:
    /// every visible terminal drew its saved frame ~170 ms before the first live one, and the swap waited out
    /// its 400 ms bound as a mismatch).
    public func whenContentReady(_ ready: @escaping @MainActor () -> Void) {
        whenReady(.sidebar) { [weak self] in self?.whenReady(.tabs) { self?.whenDrawn(.pane) { ready() } } }
    }

    /// The first region `whenContentReady` still waits on ("sidebar", "tabs", "pane.N" with N held
    /// views not drawn, "pane.none" when no pane view was ever held), or nil when content is ready.
    /// The swap names it when it times out, so a mismatch says which region was late.
    public func contentWaiting() -> String? {
        if !isReady(.sidebar) { return "sidebar" }
        if !isReady(.tabs) { return "tabs" }
        guard !isDrawn(.pane) else { return nil }
        return held[.pane].map { "pane.\(Self.onScreen($0).count)" } ?? "pane.none"
    }

    /// Whether `region` shows content: ready, or it held views and each of them on screen has drawn its saved
    /// content. A held view off screen (the hidden pane spare `IdleSpare` parks in the layout, Cmd-N's reserved
    /// workspace parked out of the window's sight, a parked companion) draws nothing stage 0's image shows and
    /// never draws a saved frame, so it is not waited for: counting it held the swap to its 400 ms bound.
    public func isDrawn(_ region: LaunchRegion) -> Bool {
        isReady(region) || held[region].map { Self.onScreen($0).isEmpty } ?? false
    }

    /// The views of `table` a person could see: not hidden, not parked (``NSView/isParkedOrHasParkedAncestor``),
    /// not at zero alpha (`addPrewarmedSubview`'s mount).
    private static func onScreen(_ table: NSHashTable<NSView>) -> [NSView] {
        table.allObjects.filter { view in
            guard !view.isHiddenOrHasHiddenAncestor, !view.isParkedOrHasParkedAncestor else { return false }
            var current: NSView? = view
            while let shown = current { if shown.alphaValue == 0 { return false }; current = shown.superview }
            return true
        }
    }

    /// Runs `work` once `region` shows content, saved or live (``isDrawn(_:)``; at once when it does).
    public func whenDrawn(_ region: LaunchRegion, _ work: @escaping @MainActor () -> Void) {
        if isDrawn(region) { work() } else { drawnWaiters[region, default: []].append(work) }
    }

    private func runDrawn(_ region: LaunchRegion) {
        guard isDrawn(region) else { return }
        for work in drawnWaiters.removeValue(forKey: region) ?? [] { work() }
    }

    /// Runs `work` once: when `region` is ready, or `wait` from now when it is not by then. A region
    /// nothing holds never becomes ready (Home, when every window restores another workspace: no
    /// hold, so no deadline), so work that must run every launch waits for it with this.
    public func whenReady(_ region: LaunchRegion, orAfter wait: Duration, _ work: @escaping @MainActor () -> Void) {
        guard !isReady(region) else { return work() }
        let once = RunOnce(work)
        let timer = DemandTimer(owner: "launch.reveal-wait.\(region.rawValue)", clock: clock)
        let id = ObjectIdentifier(timer)
        waits[id] = timer
        waiters[region, default: []].append { [weak self] in self?.waits.removeValue(forKey: id)?.cancel(); once.run() }
        timer.schedule(after: wait) { @MainActor [weak self] in self?.waits.removeValue(forKey: id); once.run() }
    }

    /// `region`'s data arrived: what waits on it runs. Later calls do nothing.
    public func markReady(_ region: LaunchRegion) {
        guard ready.insert(region).inserted else { return }
        held.removeValue(forKey: region)
        for work in waiters.removeValue(forKey: region) ?? [] { work() }
        runDrawn(region)
    }

    /// The deadline passed with `region`'s data still missing: it shows anyway.
    private func expire(_ region: LaunchRegion) {
        if !isReady(region) { shownByDeadline.insert(region) }
        markReady(region)
    }

    /// `view` has its data before its region (a terminal's frame from the last quit): it is no
    /// longer tracked with the region's other views.
    public func release(_ view: NSView) {
        guard held.values.contains(where: { $0.contains(view) }) else { return }
        for table in held.values { table.remove(view) }
        for region in drawnWaiters.keys { runDrawn(region) }
    }

    /// Every region is ready (or will never be): nothing stays held.
    public func markAllReady() {
        deadlineTimer.cancel()
        for timer in ownDeadlines.values { timer.cancel() }
        for region in LaunchRegion.allCases { markReady(region) }
    }
}

/// Work that runs at most once, whichever of its callers comes first (``LaunchReveal/whenReady(_:orAfter:_:)``).
@MainActor
private final class RunOnce {
    private var work: (@MainActor () -> Void)?

    init(_ work: @escaping @MainActor () -> Void) { self.work = work }

    func run() {
        let work = self.work
        self.work = nil
        work?()
    }
}

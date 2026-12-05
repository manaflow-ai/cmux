import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups

/// Instant new tab (plans/cmux-next/new-tab.md section 2): ONE prewarmed new tab page per app (Lawrence: "a pool of 1"),
/// loaded, rendered and connected to acpmux, parked out of sight in the key main window. When another main window becomes key
/// the parked page moves there (a reparent, no reload). Opening the new tab page in any window adopts it in the same main-actor
/// turn (no load, no React mount on the open path); the next spare starts ``openSettle`` after a handout (else once input is
/// quiet for ``idleInput``), so making a web view never lands in an open's frames (nor, when idle, in typing). The spare is
/// parked at the size of the pane content Cmd-T fills (the target window's focused pane) and follows it in one fit once the
/// layout is still, never in a motion's frames (RESIZE MAIN BUDGET: in a key resize's spring that fit cost a frame); a Cmd-T
/// during a motion puts it in its pane, whose layout sizes it (`debug.new_tab` records that as `Opening.refit`). Memory
/// pressure drops the spare; each warm asks the app's events first (``MemoryPressureEvents/allowsWarming()``). A spare exists while the new tab page is likely: a person's Cmd-T always opens it.
@MainActor
final class NewTabSparePool {
    typealias Opening = AgentPaneSpareOpening

    var idleInput: Duration = .milliseconds(750) // quiet input before the pool's own warm (a test sets it: input that never goes quiet)
    /// A focus or selected-tab change settles this long before the parked spare draws the context a Cmd-T there gives.
    static let fitSettle: Duration = .milliseconds(120)
    static let maximumOpenings = 64

    private unowned let services: AppServices
    private var slot = AgentPaneSpareSlot<AgentPaneView>(capacity: 1)
    private(set) lazy var refills = AgentPaneSpareRefiller(on: services.mainWork, inInput: { [weak self] in self?.services.inputDispatch.inputUnderWay == true }, loading: { [weak self] in self.map { $0.shownChats.loadingNow($0.services.agentTabs.views.values) } ?? [] }) { [weak self] in
        self?.prepareParked()
        self?.warmNow()
    }
    var spares: [AgentPaneView] { slot.all }
    /// How many spares the pool keeps (`debug.new_tab capacity`); one already parked over it stays until handed out.
    var capacity: Int {
        get { slot.capacity }
        set { slot.capacity = newValue; scheduleWarm() }
    }
    /// The app's level (``MemoryPressureEvents``, no copy here) is not normal: no spare until a normal reading (`debug.new_tab memory_pressure`).
    var pressured: Bool { memoryPressure.isPressured }

    /// Keeps `count` prewarmed New Tab pages parked during onboarding; `nil` restores capacity 1.
    func setOnboardingPrewarm(count: Int?, in window: NSWindow?) {
        guard let count, count > 1 else { slot.capacity = 1; return }
        usedThisSession = true; slot.capacity = count; if let window { retarget(window) }; warmNative(); scheduleWarm()
    }
    /// The chat renderer recycle holds the pool empty while the old renderer exits (``holdEmpty()``).
    private var held = false
    private let parking = PageOffscreenParking()
    /// The main window the spare parks in (the key one, or the last key one).
    private(set) weak var target: NSWindow?
    /// The pool's own warm after quiet input (one warm per arm: a fire an arm replaced does nothing).
    private let warm = AgentPaneSpareWarm()
    /// The app's memory pressure events: a warning or critical level drops the spare, and each warm asks them first.
    private let memoryPressure: MemoryPressureEvents
    private var pressureObservation: MainActorHandlerRegistration<MemoryPressureLevel>?
    private var usedThisSession = false
    private var windowObservers: [any NSObjectProtocol] = []
    private(set) var openings: [Opening] = []
    /// Main-thread time of the last move of the parked spare to another window.
    private(set) var lastRetargetMilliseconds: Double?

    /// The native New Tab page's spare (`tabs.nativeNewTabPage`): one AppKit page, made and laid out
    /// in the parking view at the target pane's size at a quiet moment, so Cmd-T shows it with no
    /// build or layout (cmux19-perf: a cold native page showed on the 4th frame, 51 ms p50).
    private(set) var nativeSpare: NativeNewTabHostingView?
    /// Spares an open took, until the pane makes its tab's view (``claimNative(_:)``).
    private var nativeAdoptions: [String: NativeNewTabHostingView] = [:]
    private var wantsNative: Bool { services.settings?.snapshot.nativeNewTabPage == true }

    /// Makes the native spare now, parked in the target window (no-op when the setting is off, a
    /// spare is parked, held empty, pressured, or no window is the target). The warm timer calls it; tests call it directly.
    func warmNative() {
        guard wantsNative, nativeSpare == nil, !pressured, !held, let content = target?.contentView else { return }
        park(in: content)
        let host = BenchSpans.measure("pool.makeNativeSpare") { NativeNewTabView.hosted(NativeNewTabModel(page: NewTabPage.sparePage(services), actions: NativeNewTabActions())) }
        host.frame = parking.bounds; host.autoresizingMask = [.width, .height]
        parking.addSubview(host); host.layoutSubtreeIfNeeded(); nativeSpare = host
    }

    /// The parked native spare for the new tab `key`, out of the parking view, or nil (the page is made
    /// cold). The pane's view for `key` claims it (``claimNative(_:)``); the next spare follows when input is quiet.
    func takeNative(for key: String) -> NativeNewTabHostingView? {
        guard let host = nativeSpare else { if pressured { scheduleWarm() }; return nil } // the warm asks the level again
        defer { refills.afterOpen(shown: nil, still: nil) }
        nativeSpare = nil; host.removeFromSuperview(); nativeAdoptions[key] = host
        return host
    }

    /// Tab `key` shows a spare already made (its showing builds nothing: the presentation budget allows it now).
    func hasNativeAdoption(_ key: String) -> Bool { nativeAdoptions[key] != nil }

    /// The spare taken for tab `key`, once.
    func claimNative(_ key: String) -> NativeNewTabHostingView? { nativeAdoptions.removeValue(forKey: key) }

    /// In place of ``AgentTabs/makeSpare(_:)`` (WebKit's first load, on the main thread): tests stall it.
    var makeSpare: ((AgentPaneNewTab) -> AgentPaneView?)?
    init(services: AppServices, memoryPressure: MemoryPressureEvents) {
        self.services = services
        self.memoryPressure = memoryPressure
    }

    /// At launch: probes WebKit's setup off the main thread, no spare yet (a first load held launch >10 s, cua-2).
    func prewarm() {
        if services.agentTabs.canHostChat { webKit.probe { [weak self] in self?.scheduleWarm() } }
    }

    /// WebKit's setup on this host; a slow one gets no spare until it is asked again (``WebKitSetupGate/recheck``).
    let webKit = WebKitSetupGate()
    /// At launch: follow the key main window; park in the first visible one.
    func start() {
        services.agentTabs.recycle = { [weak self] view in self?.recycle(view) ?? false }
        services.agentTabs.poolRole = { [weak self] view in self?.role(of: view) }
        // A closed page whose release never came left the window: the census closes it when no tab holds it.
        returns.onExpired = { [weak tabs = services.agentTabs] in tabs?.scheduleOrphanSweep() }
        // The first page of a new workspace (Cmd-N, an empty window's New Tab page) adopts the
        // spare too, so a cold Cmd-N shows a page that already loaded (cx-ec99).
        services.agentTabs.takeSpare = { [weak self] refill in
            guard let self, let window = self.services.keyWindowSource().flatMap(self.mainWindow) ?? self.target else { return nil }
            let start = ContinuousClock.now
            let spare = self.take(for: window, size: nil, refill: refill)
            if refill != .idle { self.record(.init(spare: spare != nil, crossWindow: spare?.crossWindow == true, milliseconds: Self.milliseconds(since: start))) } // idle work opens nothing
            return spare?.view
        }
        // A tab opening an existing chat of this Mac adopts it only once its client is connected
        // (AgentPaneSpareAdoption): it switches to the chat in place. One still connecting stays here,
        // and the tab opens cold as before: adopted, it would hold the open behind its chat list.
        services.agentTabs.takeConnectedSpare = { [weak self] in
            guard let self else { return nil }
            guard let spare = slot.peek,
                  let window = self.services.keyWindowSource().flatMap(self.mainWindow) ?? self.target else {
                AgentPaneSpareOutcome.empty.trace(into: services.agentTabs.retirer.sources)
                return nil
            }
            guard spare.model.servesExistingChat else {
                AgentPaneSpareOutcome.unready.trace(into: services.agentTabs.retirer.sources)
                return nil
            }
            return take(for: window, size: nil, refill: .afterPaint)?.view
        }
        observeWindows()
        if let window = services.keyWindowSource().flatMap(mainWindow) ?? services.windows.controllers.compactMap(\.window).first(where: \.isVisible) {
            retarget(window)
        }
    }

    private func mainWindow(_ window: NSWindow) -> NSWindow? {
        services.windows.controllers.contains { $0.window === window } ? window : nil
    }

    /// The parked spare follows the key main window; a closing target hands
    /// it to another main window (window notifications, no scan).
    private func observeWindows() {
        guard windowObservers.isEmpty else { return }
        let center = NotificationCenter.default
        windowObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) {
            [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { // main-proof: observer on queue: .main
                guard let self, let window = window.flatMap(self.mainWindow) else { return }
                self.retarget(window)
            }
        })
        windowObservers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) {
            [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { // main-proof: observer on queue: .main
                guard let self, let window, window === self.target else { return }
                let next = self.services.windows.controllers.compactMap(\.window).first { $0 !== window && $0.isVisible }
                if let next { self.retarget(next) } else { self.dropAll() }
            }
        })
    }

    /// Parks the spare in `window`: moves the parked page there (no reload),
    /// or starts one at the next quiet moment when there is none.
    func retarget(_ window: NSWindow) {
        guard window !== target else { return }
        target = window
        guard let content = window.contentView else { return }
        let start = ContinuousClock.now
        park(in: content)
        if !slot.all.isEmpty { lastRetargetMilliseconds = Self.milliseconds(since: start) } // the parked pages moved
        scheduleWarm()
    }

    /// Parks the parking view in `content`, at the target pane's size (``fitParked()``). It follows neither the window's
    /// size nor the pane's while hidden.
    private func park(in content: NSView) {
        if parking.superview !== content {
            parking.autoresizingMask = []
            content.addSubview(parking, positioned: .below, relativeTo: nil)
        }
        fitParked()
    }

    /// The size of the pane content a Cmd-T in the target window fills: its focused pane's.
    private var targetPaneSize: NSSize? { targetPane.map { Self.newTabContentSize(in: $0) }.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } }
    private var targetPane: PaneController? { services.windows.controllers.first { $0.window === target }?.content?.focusedPane }
    /// The context a Cmd-T in the target window gives (NewTabPage.open): the parked spare draws it (SHORTCUT FRAMES F2).
    private var preparedPage: AgentPaneNewTab {
        guard let pane = targetPane, pane.daemon.isLocal else { return NewTabPage.sparePage(services) }
        return NewTabPage.page(services, selected: pane.selectedTab, window: pane.view.window, pane: pane, paletteActions: false)
    }
    private var preparedFor: [AnyHashable]?
    private var targetIdentity: [AnyHashable]? { targetPane.map { [ObjectIdentifier($0), $0.selectedTab?.id, services.newTabChoices.revision] } }
    private let prepareTimer = DemandTimer(owner: "NewTabSparePool.prepare")
    func choicesDidChange() { schedulePrepare() }
    /// After the settle, never in an input's turn (a key window change, Cmd-T's refill).
    private func schedulePrepare() { prepareTimer.schedule(after: Self.fitSettle) { @MainActor [weak self] in self?.prepareParked() } }
    /// Prepares put off before handshake/first paint (tests wait on it); tracks parked & reserved waits.
    private(set) var deferredPrepares = 0; private var preparer = AgentPaneNewTabPreparer()
    /// Prepares parked spares and the reserved Cmd-N workspace once handshaked and painted; never while an open settles.
    private func prepareParked() {
        guard !refills.isOpening else { return }
        services.agentTabs.prepareReservedWorkspace(on: services.daemon, using: &preparer) { [weak self] in self?.schedulePrepare() }
        let page = preparedPage
        for view in slot.all where view.superview === parking {
            if case .ready(let prepared) = BenchSpans.measure("pool.prepare", { preparer.prepare(view, page: page) { [weak self] in self?.schedulePrepare() } }) {
                if view === slot.peek { preparedFor = targetIdentity }
                if prepared { view.redraw.afterNextFrame { [weak self, weak view] in view.map { self?.snapshotParked($0) } } }
            } else { deferredPrepares += 1 }
        }
    }

    private lazy var fits = FrameBatchQueue(owner: "NewTabSparePool.fit", budgeted: .background, on: services.mainWork)

    /// The spare for a new tab page in `window`, or nil (the page loads cold).
    /// A spare parked in another window is adopted all the same (a reparent).
    /// The caller adopts it at once; the next spare follows as `refill` says.
    /// `refit` is true when the spare waited at another size than `size`, the one it shows at
    /// (nil: not known yet, Cmd-N): its adoption resizes it.
    func take(for window: NSWindow?, size: NSSize?, refill: AgentPaneSpareRefill = .now, still: AgentPaneSpareRefiller.Still? = nil) -> (view: AgentPaneView, crossWindow: Bool, refit: Bool)? {
        if refill != .idle { usedThisSession = true } // idle work (Cmd-N's reservation) served no open: a launch keeps one page
        observeWindows()
        if target == nil, let window { retarget(window) }
        guard let view = size.flatMap({ target in
            slot.take(preferring: { abs($0.frame.width - target.width) <= 1 && abs($0.frame.height - target.height) <= 1 })
        }) ?? slot.take() else { if pressured { scheduleWarm() }; return nil } // the warm asks the level again
        spareFrames.cancel()
        // Hand the parked page out now; its replacement comes once this open settled (`still`), the quiet-input warm
        // as the backstop. The next spare already has its own cover: the key's turn captures nothing.
        defer {
            scheduleWarm()
            if refill == .afterPaint { refills.afterPaint(of: view) } else { refills.afterOpen(shown: refill == .now ? view : nil, still: still) } // .idle: its page draws no frame yet
        }
        covers.forget(view)
        view.autoresizingMask = [.width, .height]
        view.isHidden = false
        if refill != .idle { view.handOutOpenTiming() } // the tab's open starts here, not at the spare's load; a reservation opens nothing
        // The launch's page took the prewarmed spare: the next one starts once that page painted,
        // not after quiet input, so a Cmd-N right after launch finds a page loading (cx-ec99).
        if !warmedOnce {
            warmedOnce = true
            view.model.whenPainted { Task { @MainActor [weak self] in self?.warmNow() } }
        }
        if let size { opening[ObjectIdentifier(view)] = size } else { opening.removeValue(forKey: ObjectIdentifier(view)) }
        return (view, window !== target, size.map { abs(view.frame.width - $0.width) > 1 || abs(view.frame.height - $0.height) > 1 } ?? false)
    }

    /// Spares handed out and the size each opening shows it at, keyed by view identity until claimed or retired.
    private var opening: [ObjectIdentifier: NSSize] = [:]
    private let covers = AgentPaneSpareCovers(), spareFrames = AgentPaneNewTabSpareFrames()
    func openingSize(of view: AgentPaneView) -> NSSize? { opening.removeValue(forKey: ObjectIdentifier(view)) }
    /// A closed new tab page that never became a chat or a terminal: reset to
    /// the spare context (the page remounts its screen) and parked as the
    /// spare, so the close does no teardown and the pool builds nothing (R81).
    /// False when the slot is full or no page is likely.
    /// Why the last closed new tab page was not recycled (`debug.new_tab`).
    private(set) var lastRecycleRefusal: String?

    func recycle(_ view: AgentPaneView) -> Bool {
        lastRecycleRefusal = refusal(of: view)
        guard lastRecycleRefusal == nil else { return false }
        spareFrames.cancel()
        if let content = parking.superview { parking.fit(to: targetPaneSize ?? content.bounds.size) }
        guard returns.arrived(view, in: parking, of: target) else { lastRecycleRefusal = "not in the window"; return false }
        opening.removeValue(forKey: ObjectIdentifier(view))
        BenchSpans.measure("pool.recycle") { view.clearOmnibarRowTab(); view.adoptNewTab(NewTabPage.sparePage(services)); slot.parked(view); view.parkOpenTiming() }
        schedulePrepare(); view.redraw.afterNextFrame { [weak self, weak view] in guard let self, let view, !self.refills.isOpening, view.superview === self.parking else { return }; self.snapshotParked(view) }; scheduleWarm()
        return true
    }
    private let returns = AgentPaneSpareReturns()
    /// Why the pool holds `view` (``AgentPageLiveness``): its spare, or a closed page waiting for its tab's release.
    func role(of view: AgentPaneView) -> AgentPageRole? {
        if slot.all.contains(where: { $0 === view }) { return .spare }
        return returns.holds(view) ? .returning : nil
    }
    private func refusal(of view: AgentPaneView) -> String? { // memory pressure last: under it the question reads the level, once per close (a page `keepInWindow` let go is out of the window by `recycle`)
        held ? "renderer recycle" : view.model.neverPooled ? "another machine's page" : !slot.shouldWarm ? "slot full" : view.model.newTab == nil ? "became a chat" : view.model.userTouched ? "touched by \(view.model.touchedBy ?? view.model.hostTouch.by ?? "?")"
            : target == nil ? "no target window" : view.superview !== parking && view.window !== target ? "not in the window" : !memoryPressure.allowsWarming() ? "memory pressure" : nil
    }
    /// A closed tab's page the pool can take back waits for `recycle` in the parking view, inside its window (`AgentPaneSpareReturns`).
    func keepInWindow(_ view: NSView) -> Bool {
        (view as? AgentPaneView).map { page in refusal(of: page) == nil && BenchSpans.measure("pool.park") { returns.keep(page, in: parking, of: target) } } ?? false
    }

    func record(_ opening: Opening) {
        openings.append(opening)
        if openings.count > Self.maximumOpenings { openings.removeFirst(openings.count - Self.maximumOpenings) }
    }

    /// The parked spare, for `debug.new_tab`: its window number and page view.
    var spare: (window: Int, view: AgentPaneView)? {
        guard let view = slot.peek, view.superview === parking, let window = target else { return nil }
        return (window.windowNumber, view)
    }

    /// Drops the spare (memory pressure, the last window closing).
    func dropAll() {
        warm.cancel(); preparer.reset(); opening.removeAll()
        nativeSpare?.removeFromSuperview(); nativeSpare = nil
        for host in nativeAdoptions.values { host.removeFromSuperview() }; nativeAdoptions.removeAll()
        returns.dropAll(in: parking)
        for view in slot.dropAll() { covers.forget(view); view.removeFromSuperview(); view.close() }
        spareFrames.cancel()
    }

    /// Drops the spare and makes none until ``endHold()`` (the chat renderer recycle: a spare made now would
    /// land in the renderer that is exiting).
    func holdEmpty() {
        held = true
        dropAll()
    }

    /// The recycle ended: the pool warms again after quiet input.
    func endHold() {
        held = false
        scheduleWarm()
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Double { AgentPaneSpareOpening.milliseconds(since: start) }

    // MARK: Warming

    /// Arms the quiet-input deadline; each key or click pushes it back. Under memory pressure too: the warm asks the level again.
    private func scheduleWarm() {
        guard !held else { return }
        let web = services.agentTabs.canHostChat && wantsPage
        guard target != nil, web || (wantsNative && nativeSpare == nil) else { return }
        watchMemoryPressure()
        warm.watchInput { [weak self] in self?.armWarmTimer() }
        armWarmTimer()
    }

    /// The launch warm's quiet input.
    static let openSettle: Duration = .milliseconds(250)

    /// Whether this run has warmed a spare yet: the first one starts at once, before the person
    /// types (a cold launch's first Cmd-N then finds a page that is loading or loaded, cx-ec99).
    private var warmedOnce = false
    let shownChats = AgentPaneShownChatsWait()

    private func armWarmTimer() {
        // Only the launch warm comes early, after the first frame: a `take()` that found nothing
        // (it set `usedThisSession`) must not make a web view in the person's keystroke.
        let launch = !warmedOnce && !usedThisSession
        if launch, shownChats.holds({ AgentPaneShownChatsWait.loading(services.agentTabs.views.values) + shownChats.home(shown: services.windows.shownWorkspaceIDs.allSatisfy { services.workspace(id: $0).map { $0.kind == "home" } ?? true }) }, then: { [weak self] in self?.armWarmTimer() }) { return } // Home's page too (none shown yet: it may come)
        warmedOnce = warmedOnce || launch
        warm.arm(after: launch ? Self.openSettle : idleInput) { [weak self] in self?.warmNow() }
    }

    private var wantsPage: Bool { slot.count < (usedThisSession ? slot.capacity : 1) } // a launch loads one page

    private func warmNow() {
        if refills.settled() { schedulePrepare() } // the backstop ends an open whose page never reported its frame
        warm.stopWatchingInput()
        let allowed = warm.reading { memoryPressure.allowsWarming() } // under pressure a read (the kernel's normal event can miss the app); normal ends every hold at once
        warmNative()
        guard services.agentTabs.canHostChat else { return }
        returns.expire(after: AgentPaneSpareReturns.limit, in: parking)
        guard webKit.state == .ready else { return webKit.probe { [weak self] in self?.scheduleWarm() } }
        guard wantsPage, allowed, !held, let content = target?.contentView else { return }
        let start = ContinuousClock.now, page = NewTabPage.sparePage(services)
        let made = BenchSpans.measure("pool.makeSpare") { makeSpare?(page) ?? services.agentTabs.makeSpare(page) }
        if ContinuousClock.now - start > .seconds(1) { webKit.markSlow() } // it held the main thread
        guard let view = made else { return }
        // Pre-attach the New Tab omnibar row while parked off-keypress so adopting the spare neither
        // builds a `BrowserChromeView` during `presentation.showNow` (~7 ms) nor shrinks the Chromium
        // page area on first show (which previously forced an offscreen resize wait even on exact-size hits).
        view.attachOmnibarRow(key: "", machine: nil, services: services)
        park(in: content)
        view.frame = parking.bounds
        view.autoresizingMask = [.width, .height]
        parking.addSubview(view)
        view.layoutSubtreeIfNeeded()
        slot.parked(view)
        view.parkOpenTiming() // a spare is no chat's open until a tab takes it
        snapshotParked(view)
        schedulePrepare()
        if wantsPage { scheduleWarm() }
    }

    private func watchMemoryPressure() {
        guard pressureObservation == nil else { return }
        pressureObservation = memoryPressure.observe { [weak self] level in
            if level != .normal { self?.dropAll() } else if self?.warm.isReading == false { self?.scheduleWarm() } // a normal the warm read: it makes the spare itself
        }
    }
}

extension NewTabSparePool {
    static func newTabContentSize(in pane: PaneController) -> NSSize { let scale = pane.view.window?.backingScaleFactor ?? 2; let strip = pane.hidesTabBar || pane.isAppPane ? 0 : PaneChromeMetrics.current.resolvedStripHeight(scale: scale); return NSSize(width: pane.view.bounds.width, height: max(0, pane.view.bounds.height - strip)) }
    func fitParked() {
        spareFrames.cancel()
        guard let content = parking.superview else { return }
        let size = targetPaneSize ?? content.bounds.size
        schedulePrepare()
        BenchSpans.measure("pool.fit") {
            spareFrames.fit(parking: parking, content: content, size: size, opening: refills.isOpening, views: slot.all, snapshot: snapshotParked)
        }
    }
    func paneLayoutDidChange(in window: NSWindow?) { guard let window, window === target, parking.superview != nil else { return }; if services.windows.controllers.first(where: { $0.window === window })?.content?.layoutView.isInLayoutMotion == true { spareFrames.cancel() }; if targetIdentity != preparedFor { schedulePrepare() }; services.windows.controllers.first { $0.window === window }?.content?.layoutView.whenSettled("NewTabSparePool.fit", after: Self.fitSettle, on: fits) { [weak self] in self?.fitParked() } }
    func snapshotParked(_ view: AgentPaneView) { spareFrames.snapshot(view, parking: parking, covers: covers, parked: { [weak self] in view.superview === self?.parking && self?.slot.all.contains { $0 === view } == true }, after: { [weak self, weak view] in if let view { self?.prefetchSplits(view) } }) }
    static func splitContentSize(in pane: PaneController, zone: PaneDropZone) -> NSSize? { guard var size = pane.workspace?.layoutView.newSplitPaneSize(splitting: pane.layoutPaneID, zone: zone) else { return nil }; let full = newTabContentSize(in: pane); size.height = max(0, size.height - (pane.view.bounds.height - full.height)); return size }
    static func dividerContentSize(in pane: PaneController, insertion: DividerInsertion) -> NSSize? { guard let change = insertion.sizing.first, let size = pane.workspace?.layoutView.newDividerPaneSize(splitting: change.split, ratio: change.ratio) else { return nil }; let full = newTabContentSize(in: pane); return NSSize(width: size.width, height: max(0, size.height - (pane.view.bounds.height - full.height))) }
    func prefetchSplits(_ view: AgentPaneView) {
        guard !spareFrames.active, !refills.isOpening, view.superview === parking, view === slot.peek, let pane = targetPane, pane.workspace?.layoutView.isInLayoutMotion != true, view.model.hasPainted else { return }
        let full = Self.newTabContentSize(in: pane), identity = targetIdentity, frames = AgentPaneNewTabFrame.shared, appearance = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), generation = frames.generation, sizes = [PaneDropZone.right, .bottom].compactMap { Self.splitContentSize(in: pane, zone: $0) }, cached = sizes.filter { frames.image(size: $0, appearance: appearance) != nil }, plan = NewPlacementPlan.newTabPrefetch(parked: full, splits: sizes, cached: cached), attempt: [AnyHashable] = [ObjectIdentifier(view), generation, full.width, full.height, appearance?.rawValue ?? ""] + (identity ?? []) + sizes.flatMap { [AnyHashable($0.width), AnyHashable($0.height)] }
        spareFrames.prefetch(view: view, parking: parking, covers: covers, frames: frames, appearance: appearance, generation: generation, full: full, plan: plan, attempt: attempt, valid: { [weak self, weak view, weak pane] in guard let self, let view, let pane else { return false }; return !self.refills.isOpening && view === self.slot.peek && view.superview === self.parking && self.targetIdentity == identity && self.targetPaneSize == full && pane.workspace?.layoutView.isInLayoutMotion != true }, finished: { [weak self, weak view] in guard let self, let view else { return }; if view.superview === self.parking, view === self.slot.peek { self.snapshotParked(view) } }, invalidated: { [weak self] in guard let self else { return }; self.paneLayoutDidChange(in: self.target) })
    }
}

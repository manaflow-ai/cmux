import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextPages
import CmuxNextSettings
import CmuxNextTabs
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

    unowned let services: AppServices
    var slot = AgentPaneSpareSlot<AgentPaneView>(capacity: 1)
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
    /// The chat renderer recycle holds the pool empty while the old renderer exits (``holdEmpty()``).
    private var held = false
    let parking = PageOffscreenParking()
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
    var nativeSpare: NativeNewTabHostingView?
    /// Spares an open took, until the pane makes its tab's view (``claimNative(_:)``).
    var nativeAdoptions: [String: NativeNewTabHostingView] = [:]
    var wantsNative: Bool { services.settings?.snapshot.nativeNewTabPage == true }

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
                if let window { AgentPaneNewTabFrame.shared.windowClosed(window) } // the New Tab pictures taken in it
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
    func park(in content: NSView) {
        if parking.superview !== content {
            parking.autoresizingMask = []
            content.addSubview(parking, positioned: .below, relativeTo: nil)
        }
        fitParked()
    }

    /// The size of the pane content a Cmd-T in the target window fills: its focused pane's.
    var targetPaneSize: NSSize? { targetPane.map { Self.newTabContentSize(in: $0) }.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } }
    var targetPane: PaneController? { services.windows.controllers.first { $0.window === target }?.content?.focusedPane }
    /// The context a Cmd-T in the target window gives (NewTabPage.open): the parked spare draws it (SHORTCUT FRAMES F2).
    /// `screen`: that context without the bar's places (open tabs, workspaces, favicons, history), the costly part of a
    /// page, which no screen compare reads (`drawsSameScreen`).
    private func preparedPage(screen: Bool = false) -> AgentPaneNewTab {
        guard let pane = targetPane, pane.daemon.isLocal else { return NewTabPage.sparePage(services) }
        guard screen else { return NewTabPage.page(services, selected: pane.selectedTab, window: pane.view.window, pane: pane, paletteActions: false) }
        return NewTabPage.sparePage(services).inFolder(NewTabPageMachine(services, selected: pane.selectedTab, pane: pane).cwd, projects: NewTabPage.projects(services))
    }
    /// False while the reserved Cmd-N workspace's painted page draws the screen its first page has now
    /// (`AgentTabs.firstPage(cwd:token:)`: its folder, else the folder of a page beside no tab).
    private var reservedNeedsPrepare: Bool {
        guard let tabKey = services.daemon.store.reservedWorkspace?.tabKey else { return false }
        let tabs = services.agentTabs, key = AgentTabKey(machine: services.daemon.machineID, key: tabKey)
        guard let existing = tabs.newTabPages[key], let view = tabs.views[key], view.model.hasHandshake, view.model.hasPainted else { return true }
        let screen = NewTabPage.sparePage(services).inFolder(existing.page.cwd ?? NewTabPageMachine(services, selected: nil).cwd, projects: NewTabPage.projects(services))
        return view.model.newTab?.drawsSameScreen(as: screen) != true
    }
    /// The pane a split prefetch renders for, with no selected tab: a selection draws another screen only in another
    /// folder, which the prepare compares.
    var targetIdentity: [AnyHashable]? { targetPane.map { [ObjectIdentifier($0), services.newTabChoices.revision] } }
    private let prepareTimer = DemandTimer(owner: "NewTabSparePool.prepare")
    func choicesDidChange() { schedulePrepare() }
    /// After the settle, never in an input's turn (a key window change, Cmd-T's refill).
    func schedulePrepare() { prepareTimer.schedule(after: Self.fitSettle) { @MainActor [weak self] in self?.prepareParked() } }
    /// Prepares put off before handshake/first paint (tests wait on it); tracks parked & reserved waits.
    private(set) var deferredPrepares = 0; private var preparer = AgentPaneNewTabPreparer()
    /// The pool's looks at its parked pages, and the whole pages it built for them (tests read them).
    private(set) var prepareChecks = 0, pagePrepares = 0
    /// Prepares parked spares and the reserved Cmd-N workspace once handshaked and painted; never while an open settles.
    /// A page that draws the target's screen already is left alone: a tab selection in the same folder builds no page.
    private func prepareParked() {
        guard !refills.isOpening else { return }
        prepareChecks += 1
        if reservedNeedsPrepare { services.agentTabs.prepareReservedWorkspace(on: services.daemon, using: &preparer) { [weak self] in self?.schedulePrepare() } }
        let screen = preparedPage(screen: true), parked = slot.all.filter { $0.superview === parking && $0.model.newTab?.drawsSameScreen(as: screen) != true }
        let ready = parked.contains { $0.model.hasHandshake && $0.model.hasPainted }
        let page = ready ? preparedPage() : NewTabPage.sparePage(services) // the target pane's page only when a view takes it now: a loading one only waits
        pagePrepares += ready ? 1 : 0
        for view in parked {
            if case .ready(let prepared) = BenchSpans.measure("pool.prepare", { preparer.prepare(view, page: page) { [weak self] in self?.schedulePrepare() } }) {
                guard prepared else { continue }
                // A split prefetch of the old screen stops, and the spare fits (and prefetches) again.
                if spareFrames.active { spareFrames.cancel(); paneLayoutDidChange(in: target) }
                view.redraw.afterNextFrame { [weak self, weak view] in view.map { self?.snapshotParked($0) } }
            } else { deferredPrepares += 1 }
        }
    }

    private lazy var fits = FrameBatchQueue(owner: "NewTabSparePool.fit", budgeted: .background, on: services.mainWork)
    func paneLayoutDidChange(in window: NSWindow?) { guard let window, window === target, parking.superview != nil else { return }; if services.windows.controllers.first(where: { $0.window === window })?.content?.layoutView.isInLayoutMotion == true { spareFrames.cancel() }; services.windows.controllers.first { $0.window === window }?.content?.layoutView.whenSettled("NewTabSparePool.fit", after: Self.fitSettle, on: fits) { [weak self] in self?.fitParked() } }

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
        opening = (ObjectIdentifier(view), size)
        return (view, window !== target, size.map { abs(view.frame.width - $0.width) > 1 || abs(view.frame.height - $0.height) > 1 } ?? false)
    }

    /// The spare taken last and the size its opening shows it at, when known.
    private var opening: (view: ObjectIdentifier, size: NSSize?)?
    let covers = AgentPaneSpareCovers(), spareFrames = AgentPaneNewTabSpareFrames()
    func openingSize(of view: AgentPaneView) -> NSSize? { opening.flatMap { $0.view == ObjectIdentifier(view) ? $0.size : nil } }
    /// A closed new tab page that never became a chat or a terminal: reset to
    /// the spare context (the page remounts its screen) and parked as the
    /// spare, so the close does no teardown and the pool builds nothing (R81).
    /// False when the slot is full or no page is likely.
    /// Why the last closed new tab page was not recycled (`debug.new_tab`).
    private(set) var lastRecycleRefusal: String?

    func recycle(_ view: AgentPaneView) -> Bool {
        lastRecycleRefusal = refusal(of: view)
        guard lastRecycleRefusal == nil, returns.arrived(view, in: parking, of: target) else { lastRecycleRefusal = lastRecycleRefusal ?? "not in the window"; return false }
        BenchSpans.measure("pool.recycle") {
            view.clearOmnibarRowTab()
            view.adoptNewTab(NewTabPage.sparePage(services))
            slot.parked(view)
            view.parkOpenTiming()
        }
        schedulePrepare()
        if !refills.isOpening { snapshotParked(view) } // never a capture while an open settles (as `fitParked`)
        scheduleWarm()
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
        warm.cancel()
        spareFrames.cancel()
        nativeSpare?.removeFromSuperview()
        nativeSpare = nil
        preparer.reset()
        for view in slot.dropAll() {
            covers.forget(view)
            view.removeFromSuperview()
            view.close()
        }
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
    func scheduleWarm() {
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
            if level != .normal {
                self?.dropAll()
                AgentPaneNewTabFrame.shared.dropAll() // the New Tab pictures too: up to four decoded page areas
            } else if self?.warm.isReading == false { self?.scheduleWarm() } // a normal the warm read: it makes the spare itself
        }
    }
}

package import CmuxNextCompat
package import CmuxNextWakeups

/// Warms what a window is likely to show next, so its show draws real content in its first frame
/// (plans/cmux-next/workspace-prewarm-DESIGN.md). One per window; `View` is the window's workspace view.
///
/// Signals, each a guess that becomes an intent only after it rests for the hover dwell (`HoverWakeGate`, 100 ms, off
/// the main thread, so a sweep over the sidebar or a held arrow key starts nothing): the pointer on a sidebar row or an
/// arrow-key step heading for one (``noteRow(_:)``), the pointer on a screen tab (``noteScreen(_:)``), a rest on a pane
/// tab (``stripRest(on:order:attach:)``, whose own dwell already ran), and the signals that are not hovers
/// (plans/cmux-next/workspace-prewarm-DESIGN.md, "More signals"): a shown workspace or tab that rests (a keyboard step
/// through workspaces or tabs heads on: ``didShow(_:)``, ``noteSelected(_:order:)``), a held Command or Control
/// whose digit chips show (``digitHold(targets:)``), a tab row in the sidebar (``noteSidebarTab(_:)``)
/// and a tab that just asked for attention (``attention(_:)``).
///
/// Levers, cheapest first, all inside ``WorkspacePrewarmBudget``:
/// 1. Attach ahead: shown terminals of a neighbor row, of a rested screen or beside a rested strip tab start their
///    daemon attach hidden (a socket and a replay, no surface); the surface takes it at the show.
/// 2. Content ahead: the tabs the show draws get their content made hidden (``Hooks/warmSteps``), one frame step each.
/// 3. Mount ahead: the rested workspace's view is built and laid out off screen in an idle frame step (``Hooks/build``);
///    the show takes it (``take(_:fits:)``) instead of a cold build.
///
/// A warm-up not shown within ``WorkspacePrewarmBudget/grace`` goes; past the view cap the oldest goes; a pressure
/// warning or worse lets every view and attachment go (``pressureDidChange(_:)``).
@MainActor
package final class WorkspacePrewarmer<View: AnyObject> {
    /// What the window answers and does; every hook runs on the main actor, in the intent's turn or a frame step.
    package struct Hooks {
        /// The workspace the window shows now.
        package var shown: @MainActor () -> String?
        /// The window's parked view of a workspace (already mounted), if any.
        package var parked: @MainActor (String) -> View?
        /// The sidebar's workspace ids in display order. O(rows): read once per intent.
        package var order: @MainActor () -> [String]
        /// The budget now (memory pressure, Low Power Mode, physical memory).
        package var budget: @MainActor () -> WorkspacePrewarmBudget
        /// Builds a workspace's view, mounts it off screen and parked; nil when the workspace is gone.
        package var build: @MainActor (String) -> View?
        package var teardown: @MainActor (View) -> Void
        /// Whether a view still waits for its show (false once shown: its show makes its own content).
        package var isWaiting: @MainActor (View) -> Bool
        /// One step per tab the view shows, at most the count given: each makes that tab's content hidden.
        package var warmSteps: @MainActor (View, Int) -> [@MainActor () -> Void]
        /// The tabs a workspace's show draws (one per pane of its active screen), whose terminals attach ahead.
        package var workspaceTabs: @MainActor (String) -> [String]
        /// The same for a screen of the shown workspace (none for the active screen).
        package var screenTabs: @MainActor (String) -> [String]
        /// Closes an attachment started ahead that no surface took (no-op once taken).
        /// Returns whether it closed one (false: a surface took it, or it was gone).
        package var dropAttach: @MainActor (String) -> Bool
        /// Starts the hidden attachment of one terminal tab by key, in any workspace of the window's machines (a
        /// sidebar tab row, a tab asking for attention); false when it is no terminal, has a surface or attaches already.
        package var attachTab: @MainActor (String) -> Bool

        package init(shown: @escaping @MainActor () -> String?, parked: @escaping @MainActor (String) -> View?,
                     order: @escaping @MainActor () -> [String], budget: @escaping @MainActor () -> WorkspacePrewarmBudget,
                     build: @escaping @MainActor (String) -> View?, teardown: @escaping @MainActor (View) -> Void,
                     isWaiting: @escaping @MainActor (View) -> Bool, warmSteps: @escaping @MainActor (View, Int) -> [@MainActor () -> Void],
                     workspaceTabs: @escaping @MainActor (String) -> [String], screenTabs: @escaping @MainActor (String) -> [String],
                     dropAttach: @escaping @MainActor (String) -> Bool, attachTab: @escaping @MainActor (String) -> Bool) {
            (self.shown, self.parked, self.order, self.budget, self.build, self.teardown, self.isWaiting) = (shown, parked, order, budget, build, teardown, isWaiting)
            (self.warmSteps, self.workspaceTabs, self.screenTabs, self.dropAttach, self.attachTab) = (warmSteps, workspaceTabs, screenTabs, dropAttach, attachTab)
        }
    }

    private let hooks: Hooks
    private let enqueue: @MainActor (@escaping @MainActor () -> Void) -> Void
    /// Premounted views by workspace id, never shown yet.
    package private(set) var views: [String: View] = [:]
    private var mounted = WorkspacePrewarmLedger()
    /// Terminals attached ahead (tab keys), so their grace lets the ones no surface took go.
    private var attached = WorkspacePrewarmLedger()
    private let graceTimer: DemandTimer
    private var rowGate: HoverWakeGate?
    private var screenGate: HoverWakeGate?
    /// A shown workspace that rests: its sidebar neighbors attach ahead (a keyboard step through workspaces).
    private var shownGate: HoverWakeGate?
    /// The workspace shown before the current one, for a keyboard run's direction (``shownRested(_:)``).
    private var shownBefore: (previous: String?, current: String?) = (nil, nil)
    /// A shown strip tab that rests: the tabs beside it attach ahead (a keyboard step through tabs).
    private var selectGate: HoverWakeGate?
    private var pendingSelect: (key: String, order: [String])?
    /// The pointer on a tab row in the sidebar.
    private var sidebarTabGate: HoverWakeGate?
    /// Workspaces a rest pointed at, not shown yet: a show within the grace is a hit, the grace's end a miss.
    private var intended = WorkspacePrewarmLedger()
    /// Tabs attached ahead because they asked for attention, oldest first: at most 4 of the app's 16, so a burst of
    /// agent notifications never pushes out the attachments a rest or a waiting pane started.
    private var attentionAttached = WorkspacePrewarmLedger()
    /// Tabs whose attention attachment went unopened through its grace, and when: a busy agent's tab that keeps
    /// notifying is not replayed again every grace while nobody opens it (``attentionCooldown``).
    private var attentionUnopened: [String: ContinuousClock.Instant] = [:]
    /// How long an unopened attention attachment keeps its tab from attaching for attention again.
    package static var attentionCooldown: Duration { .seconds(300) }
    /// Whether the rests lead to clicks; turns the costly lever (a premounted view) off while they do not.
    package private(set) var accuracy = WorkspacePrewarmAccuracy()
    /// Set by ``dropAll()`` (the window closed, memory pressure): a mount step queued before it builds nothing.
    private var generation: UInt64 = 0
    /// Intents by cause (row, screen, strip), for diagnostics and tests.
    package private(set) var counts: [String: Int] = [:]
    /// Tests and the bench: the budget when set, else the live one (``Hooks/budget``).
    package var budgetOverride: WorkspacePrewarmBudget?
    /// The budget now (a read may ask the app's pressure level again: ``Hooks/budget``).
    package var budget: WorkspacePrewarmBudget {
        let budget = budgetOverride ?? hooks.budget()
        lastBudget = budget
        return budget
    }
    /// The budget the last intent read, for diagnostics that must not read it again.
    package private(set) var lastBudget: WorkspacePrewarmBudget?
    /// The workspaces shown from a premounted view, the last 8.
    package private(set) var shownPrewarmed: [String] = []

    /// - Parameters:
    ///   - enqueue: runs a step in a later frame with idle time (the app's budgeted background queue; a test's own).
    ///   - dwell, clock: the hover gates' (tests give a manual clock).
    package init(owner: String, enqueue: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void, hooks: Hooks,
                 dwell: Duration = HoverWakeIntent.dwell, clock: any Clock<Duration> = ContinuousClock()) {
        self.hooks = hooks
        self.enqueue = enqueue
        graceTimer = DemandTimer(owner: "\(owner)Grace")
        rowGate = HoverWakeGate(owner: "\(owner)Row", dwell: dwell, clock: clock) { [weak self] target in
            if case let .workspace(id, _) = target { self?.intent(id, cause: "row") }
        }
        screenGate = HoverWakeGate(owner: "\(owner)Screen", dwell: dwell, clock: clock) { [weak self] target in
            if case let .tab(screen) = target { self?.screenIntent(screen) }
        }
        shownGate = HoverWakeGate(owner: "\(owner)Shown", dwell: dwell, clock: clock) { [weak self] target in
            if case let .workspace(id, _) = target { self?.shownRested(id) }
        }
        selectGate = HoverWakeGate(owner: "\(owner)Select", dwell: dwell, clock: clock) { [weak self] target in
            if case let .tab(key) = target { self?.selectRested(key) }
        }
        sidebarTabGate = HoverWakeGate(owner: "\(owner)SidebarTab", dwell: dwell, clock: clock) { [weak self] target in
            if case let .tab(key) = target { self?.attachOne(key, cause: "sidebarTab") }
        }
    }

    /// The app's frame-step queue (`FrameBatchQueue`, background class): each step yields to input.
    package convenience init(owner: String, on work: MainWorkScheduler, hooks: Hooks) {
        let queue = FrameBatchQueue(owner: owner, budgeted: .background, on: work)
        self.init(owner: owner, enqueue: { queue.enqueue($0) }, hooks: hooks)
    }

    // Generic main-actor class: no isolated deinit (swift-frontend 6.3.3 crashes on one in -O; check-concurrency).
    nonisolated deinit {}

    // MARK: Signals

    /// The pointer moved onto the row of workspace `id`, or an arrow step heads for it (nil: off every row). O(1).
    package func noteRow(_ id: String?) {
        rowGate?.note(id.map { .workspace($0, window: "") })
    }

    /// The pointer moved onto screen tab `screen` of the shown workspace (nil: off every screen tab). O(1).
    package func noteScreen(_ screen: String?) {
        screenGate?.note(screen.map { .tab($0) })
    }

    /// A rest on strip tab `key` (its own dwell ran): the tabs beside it in `order` attach ahead through `attach`
    /// (true: it started one).
    package func stripRest(on key: String, order: [String], cause: String = "strip", attach: (@MainActor (String) -> Bool)? = nil) {
        let attach = attach ?? hooks.attachTab
        let budget = self.budget
        var left = budget.attaches
        for neighbor in WorkspacePrewarmBudget.neighbors(of: key, in: order, radius: budget.neighborRadius) where left > 0 && attach(neighbor) {
            left -= 1
            started([neighbor])
        }
        if left < budget.attaches { counts[cause, default: 0] += 1 }
    }

    /// Workspace `id` showed in this window. A rest's guess that came true counts as a hit; once it stays shown for
    /// the dwell (a keyboard step through workspaces passes on), its sidebar neighbors attach ahead. O(1) now.
    package func didShow(_ id: String) {
        if shownBefore.current != id { shownBefore = (shownBefore.current, id) }
        if intended.contains(id) {
            _ = intended.remove(where: { _ in true }) // the rests before the hit were the scan that led to it: never misses
            accuracy.hit()
        }
        shownGate?.note(.workspace(id, window: ""))
    }

    /// Strip tab `key` showed in the focused pane (a click, Ctrl-Tab, Select Tab N): once it stays shown for the
    /// dwell, the tabs beside it in `order` attach ahead. O(1) now; a newer selection replaces it.
    package func noteSelected(_ key: String, order: [String]) {
        pendingSelect = (key, order)
        selectGate?.note(.tab(key))
    }

    /// The pointer moved onto the sidebar's row of tab `key` (nil: off every tab row). O(1).
    package func noteSidebarTab(_ key: String?) {
        sidebarTabGate?.note(key.map { .tab($0) })
    }

    /// Command or Control is held on purpose and the digit chips show (`targets`, the chips' `workspace:ID` and
    /// `tab:KEY`): the next key is likely a digit. The workspaces it selects attach their first shown terminal ahead,
    /// then the strip tabs, within one intent's attachments. The window calls it once per hold.
    package func digitHold(targets: [String]) {
        func ids(_ prefix: String) -> [String] { targets.compactMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil } }
        let workspaces = ids("workspace:"), tabs = ids("tab:")
        let budget = self.budget
        guard budget.attaches > 0 else { return }
        counts["hold", default: 0] += 1 // one per hold, whether or not a target still needed its attach
        var left = budget.attaches
        let shown = hooks.shown()
        for id in workspaces where id != shown && left > 0 {
            let keys = attachAhead(workspace: id, 1)
            left -= keys.count
            started(keys)
        }
        for key in tabs where left > 0 && hooks.attachTab(key) {
            left -= 1
            started([key])
        }
    }

    /// Terminal tab `key` asked for attention while not on screen (a finished turn, a question, a bell): a click on its
    /// banner, dot or row is likely next, so it attaches ahead. One attachment, no view.
    package func attention(_ key: String, now: ContinuousClock.Instant = .now) {
        attentionUnopened = attentionUnopened.filter { now - $0.value < Self.attentionCooldown } // at most 4 a grace: small
        guard attentionUnopened[key] == nil, attachOne(key, cause: "attention") else { return }
        for gone in attentionAttached.add(key, at: now, capacity: 4) { // pushed out by a newer one: never opened either
            attached.remove(gone)
            if hooks.dropAttach(gone) { attentionUnopened[gone] = now }
        }
    }

    // MARK: Intents

    /// The pointer or a key rested on workspace `id`: warm what its show draws, then the rows beside it. Returns the
    /// attachments it started (a step ahead's share of its rest's budget).
    @discardableResult
    package func intent(_ id: String, cause: String) -> Int {
        let budget = accuracy.applied(to: self.budget)
        guard id != hooks.shown(), budget != .none else { return 0 }
        var startedCount = 0
        counts[cause, default: 0] += 1
        _ = intended.add(id, at: .now, capacity: 16)
        armGrace()
        if let view = views[id] {
            for gone in mounted.add(id, at: .now, capacity: budget.mounts) { drop(gone) } // its grace starts over; a smaller budget lets others go
            armGrace()
            warm(view, budget: budget)
        } else if let view = hooks.parked(id) {
            warm(view, budget: budget)
        } else if budget.mounts > 0 {
            mount(id)
        } else {
            let keys = attachAhead(workspace: id, budget.contents) // no view ahead under pressure: its terminals' replay at least
            startedCount += keys.count
            started(keys)
        }
        guard budget.neighborRadius > 0 else { return startedCount }
        var left = budget.attaches
        let shown = hooks.shown()
        for neighbor in WorkspacePrewarmBudget.neighbors(of: id, in: hooks.order(), radius: budget.neighborRadius) where neighbor != shown && left > 0 {
            let keys = attachAhead(workspace: neighbor, left)
            left -= keys.count
            startedCount += keys.count
            started(keys)
        }
        return startedCount
    }

    /// The shown workspace rested: its sidebar neighbors attach ahead. When it came from the row beside it (a Next or
    /// Previous Workspace step, a click on the next row), the row one further the same way is the likely next show:
    /// it gets the rest's whole intent (``intent(_:cause:)``: a premounted view, its content, within the budget, the
    /// accuracy brake and the grace), so the next step lands on a built view instead of panes that fill in one by one.
    private func shownRested(_ id: String) {
        let budget = self.budget
        guard id == hooks.shown(), budget.neighborRadius > 0 else { return }
        let order = hooks.order()
        var left = budget.attaches // one rest's attachments, the step ahead's included
        if let ahead = WorkspacePrewarmBudget.ahead(of: id, from: shownBefore.previous, in: order) {
            left -= intent(ahead, cause: "stepAhead") // it attaches the rows beside `ahead` too, `id` excepted (shown)
        }
        var own = 0
        for neighbor in WorkspacePrewarmBudget.neighbors(of: id, in: order, radius: budget.neighborRadius) where left > 0 {
            let keys = attachAhead(workspace: neighbor, left)
            left -= keys.count
            own += keys.count
            started(keys)
        }
        if own > 0 { counts["step", default: 0] += 1 }
    }

    private func selectRested(_ key: String) {
        guard let pending = pendingSelect, pending.key == key else { return }
        pendingSelect = nil
        stripRest(on: key, order: pending.order, cause: "select")
    }

    /// Starts hidden attachments of workspace `id`'s shown terminals, stopping at `limit` started; the keys started.
    private func attachAhead(workspace id: String, _ limit: Int) -> [String] {
        attachAhead(hooks.workspaceTabs(id), limit: limit)
    }

    /// Starts hidden attachments of `keys` in order (a key with a surface, an attachment already or no terminal starts
    /// none), stopping once `limit` started; the keys started.
    private func attachAhead(_ keys: [String], limit: Int) -> [String] {
        var started: [String] = []
        for key in keys where started.count < limit && hooks.attachTab(key) { started.append(key) }
        return started
    }

    @discardableResult
    private func attachOne(_ key: String, cause: String) -> Bool {
        guard budget.attaches > 0, hooks.attachTab(key) else { return false }
        counts[cause, default: 0] += 1
        started([key])
        return true
    }

    private func screenIntent(_ screen: String) {
        let budget = self.budget
        guard budget.attaches > 0 else { return }
        let keys = attachAhead(hooks.screenTabs(screen), limit: budget.attaches)
        if !keys.isEmpty { counts["screen", default: 0] += 1 }
        started(keys)
    }

    // MARK: Levers

    /// Builds workspace `id`'s view in one idle frame step, then warms its shown tabs one step each. Each step checks
    /// again that it is still wanted (the budget, the shown and parked workspaces may have changed meanwhile).
    private func mount(_ id: String) {
        let queued = generation
        enqueue { [weak self] in
            guard let self, generation == queued else { return }
            let budget = accuracy.applied(to: self.budget)
            guard budget.mounts > 0, id != hooks.shown(), hooks.parked(id) == nil, views[id] == nil, let view = hooks.build(id) else { return }
            views[id] = view
            for gone in mounted.add(id, at: .now, capacity: budget.mounts) { drop(gone) }
            armGrace()
            warm(view, budget: budget)
        }
    }

    private func warm(_ view: View, budget: WorkspacePrewarmBudget) {
        let queued = generation
        for step in hooks.warmSteps(view, budget.contents) {
            enqueue { [weak self, weak view] in
                guard let self, generation == queued, let view, hooks.isWaiting(view) else { return } // shown meanwhile: its own show makes it
                step()
            }
        }
    }

    private func started(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        for key in keys { _ = attached.add(key, at: .now, capacity: 16) } // the cache closes its oldest past the same 16
        armGrace()
    }

    // MARK: Show, grace, pressure

    /// The show takes workspace `id`'s premounted view when `fits` accepts it (the same model, machine and guest
    /// state); one that does not fit is torn down. Nil: none.
    package func take(_ id: String, fits: (View) -> Bool) -> View? {
        guard let view = views.removeValue(forKey: id) else { return nil }
        mounted.remove(id)
        guard fits(view) else {
            hooks.teardown(view)
            return nil
        }
        shownPrewarmed = Array((shownPrewarmed + [id]).suffix(8))
        return view
    }

    /// Lets every premounted view `keeps` refuses go (its workspace closed, moved or its machine left).
    package func prune(keeps: (String, View) -> Bool) {
        for (id, view) in views where !keeps(id, view) { drop(id) }
    }

    /// Memory pressure changed: a warning or worse lets every warm-up go now.
    package func pressureDidChange(_ level: MemoryPressureLevel) {
        if level != .normal { dropAll() }
    }

    /// Lets everything go (the window closes, memory pressure) and forgets any pending rest.
    package func dropAll() {
        generation &+= 1
        rowGate?.cancel()
        screenGate?.cancel()
        shownGate?.cancel()
        selectGate?.cancel()
        sidebarTabGate?.cancel()
        pendingSelect = nil
        _ = intended.remove(where: { _ in true }) // let go by the app, not missed by the person
        for id in Array(views.keys) { drop(id) }
        for key in attached.remove(where: { _ in true }) { _ = hooks.dropAttach(key) }
        _ = attentionAttached.remove(where: { _ in true })
        graceTimer.cancel()
    }

    private func drop(_ id: String) {
        mounted.remove(id)
        if let view = views.removeValue(forKey: id) { hooks.teardown(view) }
    }

    /// One deadline for the soonest grace end.
    private func armGrace() {
        guard let first = (mounted.entries + attached.entries + intended.entries).map(\.at).min() else { return graceTimer.cancel() }
        // Justified delay: the grace itself, a one-shot deadline (never a poll); each fire re-arms for the next end.
        graceTimer.schedule(after: max(.zero, first + WorkspacePrewarmBudget.grace - .now), reason: "prewarm-grace") { @MainActor [weak self] in
            self?.graceEnded()
        }
    }

    /// Tests: the grace ends now.
    package func graceEnded(at now: ContinuousClock.Instant = .now) {
        for id in mounted.expire(at: now, grace: WorkspacePrewarmBudget.grace).gone { drop(id) }
        for key in attached.expire(at: now, grace: WorkspacePrewarmBudget.grace).gone {
            let unopened = hooks.dropAttach(key) // false: a surface took it (the tab was opened)
            if unopened, attentionAttached.contains(key) { attentionUnopened[key] = now }
            attentionAttached.remove(key)
        }
        for _ in intended.expire(at: now, grace: WorkspacePrewarmBudget.grace).gone { accuracy.miss() }
        armGrace()
    }
}

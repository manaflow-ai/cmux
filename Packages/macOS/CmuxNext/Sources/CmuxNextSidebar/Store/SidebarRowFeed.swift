import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import Observation

/// Read by every row mapping of `SidebarRowFeed` under its observation;
/// writing it fires (and so removes) that observation.
@Observable
final class SidebarRowWatchCancel {
    var epoch: UInt64 = 0
}

/// Row content observed one workspace at a time, so a status change of one
/// workspace (agent status, OSC 7501, title, unread, progress, favicon) maps
/// that one row again and never re-runs the structural sidebar pass.
///
/// The structural pass (an `ObservationStream` over order, groups, pins,
/// membership and machines) names each listed workspace with `row(_:make:)`:
/// it gets the last mapped row (or a stub for a new one) and reads nothing
/// observable, so it does not observe any row's status. After the pass,
/// outside its tracking, `fill` maps the new rows under their own
/// observation. A known row is already current: anything it read would have
/// marked it dirty. Only when the pass's by-value inputs change (`beginPass`)
/// is every row mapped and observed again. A change a row read marks it
/// dirty; one flush (per display frame in the app) maps the dirty rows again (each
/// observation fires once and is armed again, so none piles up) and hands
/// the changed ones to `onChange`.
///
/// Each row has one live observation at most: before a row is observed
/// again while its observation is still armed (the inputs changed), and
/// when a row is forgotten, the feed fires that observation through the
/// row's `Cancel` signal, so the registrar drops it, and the stale
/// callback is ignored by its generation. Observation tracking has no
/// cancel call; without this every inputs change left one registration per
/// unchanged row behind.
///
/// A batched row is observed in two parts, its stage and its finish, each by one tracking the row keeps. When only
/// its finish's observation fired, the next map keeps the stage's, still armed, and the stage's kept facts: the row
/// is encoded and asked of the rules again only when a value its stage read changed.
///
/// A row the pass names no longer (its space is not the one the window shows) is parked while
/// ``keeps`` says its workspace may list here again: it stays mapped and observed, a change it hears only marks it
/// for its next map, and the pass that names it again gets it as it is, at no cost. A space switch then maps the
/// rows that changed while their space was hidden, not every row of the space on every switch (200 maps, each
/// with its own observation, for a list that draws about 29: "changing spaces in sidebar also feels kinda slow").
@MainActor
public final class SidebarRowFeed {
    private final class Entry {
        var make: Make
        /// The last mapped row; each write moves `revision`.
        var row: SidebarWorkspace { didSet { revision &+= 1 } }
        /// Moves with every write of `row`.
        var revision: UInt64 = 0
        /// The `revision` of the row the last pass got from `row(_:machine:make:)` (`fill` writes the row only
        /// when it moved since); `.max` for a stub, which `fill` always writes.
        var namedRevision: UInt64 = .max
        /// The row's mapping has its observations armed (none fired since it mapped).
        var armed = false
        /// One of its observations fired and another may still be registered (a batched row observes its stage
        /// and its finish apart): the next `disarm` fires the cancel signal to drop it, unless only the finish fired.
        var lingering = false
        /// The stage's observation fired since the row mapped (a row with no batch: its one observation).
        var stageFired = false
        /// The stage's armed observation was made with the row's current `make` (a pass that names the row hands a
        /// new one, whose stage may read other values: its next map stages and observes again).
        var stageCurrent = false
        /// The generation of its registrations (`disarm` moves it); a callback of an older one is stale.
        var generation: UInt64 = 0
        let cancel = SidebarRowWatchCancel()
        /// Its stage's and its finish's observations, each armed at most once, kept from map to map: a map after
        /// only the finish's fired runs the stage under its still armed one (no new registration, no cancel).
        let stageTracking = SingleArmedTracking(), finishTracking = SingleArmedTracking()
        /// What its batch kept of its last stage (``Make/staged``): a map after only the finish's fired adds the row
        /// again from it, with no stage. Nil after a `disarm`.
        var kept: Any?
        /// Its last map got no row (its batch could not run): nothing it read may tell it to map again.
        var unmapped = false
        /// The pass that last named the row.
        var pass: UInt64
        /// No pass names the row now and `keeps` held it: nothing draws it, so a change marks it and maps nothing.
        var parked = false

        init(make: Make, row: SidebarWorkspace, pass: UInt64) {
            self.make = make
            self.row = row
            self.pass = pass
        }
    }

    private var entries: [WorkspaceID: Entry] = [:]
    var listings: [WorkspaceID: Listing] = [:]
    /// Listings the pass ran (new or stale) that `fill` observes; listings whose observation fired, for the check.
    var unarmedListings: [WorkspaceID] = []
    var staleListings: Set<WorkspaceID> = []
    var listingCheckScheduled = false
    let listingFlips = SidebarListingFlips()
    private var dirty: Set<WorkspaceID> = []
    private var flushScheduled = false
    private(set) var pass: UInt64 = 0
    /// The by-value inputs of the last pass, and whether a pass since the last `fill` changed them.
    private var inputs: AnyHashable?
    private var inputsChanged = false
    /// Rows mapped again since the last structural pass (the next `fill` maps only new rows).
    private var named: [WorkspaceID] = []
    /// Changed rows, at most once per flush.
    public var onChange: (([SidebarWorkspace]) -> Void)?
    /// Runs one flush later. The app hands the display frame (`FrameBatcher`): the row patches of
    /// a frame then land in that frame's display-link callback, beside the scroll's own update, so
    /// the frame has one commit (a main-actor task ran them between frames, a second commit that
    /// delayed the next frame's scroll update: scroll hitches with ticking rows, perf round 2).
    public typealias Schedule = (@escaping @MainActor @Sendable () -> Void) -> Void
    let schedule: Schedule
    /// Whether a workspace no pass names now may list here again (the app: this window still owns it), so its row
    /// and its listing stay parked. False forgets them: a closed workspace, one moved to another window.
    let keeps: @MainActor (WorkspaceID) -> Bool
    /// The parked rows and listings, apart from the ones the last pass named: a pass and its fill walk only the rows
    /// they list. And whether a check of the parked ones against `keeps` is scheduled.
    private var parkedEntries: [WorkspaceID: Entry] = [:]
    var parkedListings: [WorkspaceID: Listing] = [:]
    private var parkedCheckScheduled = false
    /// The values every row may read one key of (``sharedInput(_:read:)``), by key.
    private var sharedInputs: [AnyHashable: SidebarRowSharedInput] = [:]
    /// Observation registrations the row mappings armed (a stage or a finish each), for tests.
    private(set) var registrations = 0

    /// `schedule` defaults to the next main-actor turn. `keeps` defaults to no workspace: a row no pass names is
    /// forgotten at once.
    public init(schedule: Schedule? = nil, keeps: @escaping @MainActor (WorkspaceID) -> Bool = { _ in false }) {
        // task-owner: the feed; one flush per main-actor turn after the store's batch applies
        self.schedule = schedule ?? { work in Task { @MainActor in work() } }
        self.keeps = keeps
    }

    /// Starts a structural pass (call first in the pass's tracked closure).
    /// `inputs` are the values the pass hands every row's mapping by value
    /// (the muted set, the New Tab pages, whether unread shows): when they
    /// change, `fill` maps and observes every row again. Everything else a
    /// mapping needs it must read itself, so its own observation covers it.
    public func beginPass(inputs: AnyHashable) {
        pass &+= 1
        named.removeAll(keepingCapacity: true)
        if inputs != self.inputs {
            inputsChanged = true
            // A rule reads the pass's inputs by value too (whether the Home item shows the Home workspaces).
            for listing in listings.values { disarm(listing) }
            listings.removeAll()
            unarmedListings.removeAll()
            staleListings.removeAll()
            // A parked row was mapped with the old inputs: it maps again when a pass names it.
            forgetParked()
        }
        self.inputs = inputs
    }

    /// Forgets every row and stops reporting (the window closed).
    public func reset() {
        onChange = nil
        for entry in entries.values { disarm(entry) }
        entries.removeAll()
        dirty.removeAll()
        for listing in listings.values { disarm(listing) }
        listings.removeAll()
        unarmedListings.removeAll()
        staleListings.removeAll()
        forgetParked()
        sharedInputs.removeAll()
    }

    /// The input `key` (made with `read` on first ask; `read` runs outside every row's tracking, never in the pass's).
    /// A row's mapping reads one key of it (``SidebarRowSharedInput/value(_:)``) in place of the shared dictionary.
    public func sharedInput(_ key: AnyHashable, read: @escaping () -> [String: String]) -> SidebarRowSharedInput {
        if let input = sharedInputs[key] { return input }
        let input = SidebarRowSharedInput(read: read) { [weak self] in self?.sharedInputChanged() }
        sharedInputs[key] = input
        return input
    }

    /// A shared input's dictionary changed: the next flush reads it again before it maps a row.
    private func sharedInputChanged() {
        guard !flushScheduled else { return }
        flushScheduled = true
        schedule { [weak self] in self?.flush() }
    }

    private func forgetParked() {
        for entry in parkedEntries.values { disarm(entry) }
        parkedEntries.removeAll()
        for listing in parkedListings.values { disarm(listing) }
        parkedListings.removeAll()
    }

    /// The row of `id` for the structural pass: the last mapped row, or a
    /// stub until `fill` maps it. `make` maps it from its store; it runs
    /// later, outside the pass's tracking.
    public func row(_ id: WorkspaceID, machine: MachineID, make: @escaping () -> SidebarWorkspace) -> SidebarWorkspace {
        row(id, machine: machine, make: Make(make))
    }

    /// ``row(_:machine:make:)`` for a row that may map in a batch.
    public func row(_ id: WorkspaceID, machine: MachineID, make: Make) -> SidebarWorkspace {
        named.append(id)
        if let entry = entries[id] ?? unparkedEntry(id) {
            entry.make = make
            entry.stageCurrent = false
            entry.pass = pass
            entry.namedRevision = entry.revision
            return entry.row
        }
        let stub = SidebarWorkspace(id: id, machineID: machine, title: "")
        entries[id] = Entry(make: make, row: stub, pass: pass)
        return stub
    }

    /// `sections` with every row the last pass named filled in: a new row
    /// mapped under its own observation, a known one as last mapped (all of
    /// them again when the pass's inputs changed). Parks or forgets the rows
    /// the pass did not name (`keeps`). Each row keeps its row state from
    /// `sections`. Call outside any observation tracking.
    ///
    /// Writes only the rows that differ from what the pass got (new rows, rows mapped again here or by a flush
    /// since): a reorder writes none, so its cost does not grow with the sidebar (a rewrite of every row was
    /// most of a reorder's main-thread time at 400 workspaces, and typing in a terminal waited on it:
    /// sidebar-churn-typing.py).
    public func fill(_ sections: [SidebarSection]) -> [SidebarSection] {
        SidebarPerfCounters.add(.rebuilds)
        return SidebarPerfCounters.timed { fillNow(sections) }
    }

    private func fillNow(_ sections: [SidebarSection]) -> [SidebarSection] {
        var parkedNow = false
        for (id, entry) in entries where entry.pass != pass {
            entries[id] = nil
            // A row mapped with the inputs this pass replaced is not kept: no later pass would map it again.
            guard !inputsChanged, keeps(id) else {
                disarm(entry)
                continue
            }
            // Its pending patch has no row to land on; it maps when a pass names it again (`armed` is false).
            (entry.parked, parkedNow) = (true, true)
            dirty.remove(id)
            parkedEntries[id] = entry
        }
        // Also while any row is parked: a parked workspace that closed or left the window tells nobody (no row parks, none hears it).
        if armListings() || parkedNow || !parkedEntries.isEmpty || !parkedListings.isEmpty { scheduleParkedCheck() }
        var rows: [SidebarWorkspace] = []
        let remap = inputsChanged
        inputsChanged = false
        // A row whose content changed since its last map (dirty) keeps that row here: the scheduled flush maps it
        // and sends it as a patch. Mapped here, a tick's status would ride this pass as a structural set (hitch17:
        // a sidebar reload and an anchored offset shift every 1-2 s under 50 ticking terminals).
        let due = named.filter { id in entries[id].map { remap || (!$0.armed && !dirty.contains(id)) } ?? false }
        for (entry, row) in map(due) { entry.row = row }
        for id in named {
            guard let entry = entries[id] else { continue }
            // The pass holds this row already, unless it was a stub or was mapped again since.
            if entry.revision != entry.namedRevision { rows.append(entry.row) }
            entry.namedRevision = entry.revision
        }
        if remap { dirty.subtract(named) }
        return SidebarRowIndex.patching(rows, in: sections)
    }

    /// Maps the rows of `ids` (each once) under observations that mark each dirty on its next change, every batch in
    /// one call (``Make/rows(_:kept:observing:keep:)``). A batched row is observed twice, its stage and its finish, both
    /// under its cancel signal. A row whose finish alone heard a change since its make staged it keeps its stage: the
    /// stage's observation is still armed and covers every value the stage read, none of which changed, so the row
    /// comes back from its kept stage (or its stage runs untracked) and only its finish is observed again. Any other
    /// row's observations still armed are removed first. A row whose batch could not run is not in the result: it
    /// keeps its last row, its stage stays observed, and the next change it read maps it again (or the pass that
    /// shows its space again: `unparkedEntry`).
    private func map(_ ids: [WorkspaceID]) -> [(Entry, SidebarWorkspace)] {
        for input in sharedInputs.values { input.refresh() } // the rows below read their keys as they are now
        var seen = Set<WorkspaceID>(), picked: [(id: WorkspaceID, entry: Entry)] = [], kept: [Any?] = []
        for id in ids where seen.insert(id).inserted {
            guard let entry = entries[id] else { continue }
            let keepsStage = entry.stageCurrent && entry.lingering && !entry.armed && !entry.stageFired
            if !keepsStage { disarm(entry) }
            kept.append(keepsStage ? entry.kept : nil)
            (entry.armed, entry.lingering, entry.stageCurrent) = (true, false, true)
            SidebarPerfCounters.add(.rowMaps)
            picked.append((id, entry))
        }
        let rows = Make.rows(picked.map(\.entry.make), kept: kept) { index, step, body in
            let (id, entry) = picked[index]
            let generation = entry.generation, cancel = entry.cancel, stage = step == .stage
            let tracking = stage ? entry.stageTracking : entry.finishTracking, armings = tracking.armings
            tracking.track(shape: []) {
                _ = cancel.epoch
                body(tracking.armings != armings) // `track` counts an arming before it runs the step
            } onChange: { [weak self] in
                MainDelivery().run { self?.markDirty(id, generation: generation, stage: stage) }
            }
            registrations += tracking.armings - armings
        } keep: { index, facts in
            let entry = picked[index].entry
            entry.kept = facts
        }
        return zip(picked, rows).compactMap { pick, row in
            pick.entry.unmapped = row == nil
            if row == nil { pick.entry.kept = nil }
            return row.map { (pick.entry, $0) }
        }
    }

    /// Removes `entry`'s armed observations: the write fires them (the registrar
    /// drops them) and the new generation makes their callbacks no-ops. Its kept stage goes with them.
    private func disarm(_ entry: Entry) {
        entry.generation &+= 1
        entry.kept = nil
        defer { (entry.stageFired, entry.stageCurrent) = (false, false) }
        guard entry.armed || entry.lingering else { return }
        entry.armed = false
        entry.lingering = false
        entry.cancel.epoch &+= 1
    }

    /// The parked rows and listings whose workspace `keeps` holds no longer are forgotten. It runs after a fill
    /// while any is parked and after a change one of them heard, never in an input's turn.
    func scheduleParkedCheck() {
        guard !parkedCheckScheduled else { return }
        parkedCheckScheduled = true
        schedule { [weak self] in self?.checkParked() }
    }

    private func checkParked() {
        parkedCheckScheduled = false
        for (id, entry) in parkedEntries where !keeps(id) {
            disarm(entry)
            parkedEntries[id] = nil
        }
        for (id, listing) in parkedListings where !keeps(id) {
            disarm(listing)
            parkedListings[id] = nil
        }
    }

    /// The parked row of `id`, listed again by the pass that names it; nil when none is parked.
    private func unparkedEntry(_ id: WorkspaceID) -> Entry? {
        guard let entry = parkedEntries.removeValue(forKey: id) else { return nil }
        entry.parked = false
        if entry.unmapped { disarm(entry) } // the pass that names it maps it again, as it did before rows parked
        entries[id] = entry
        return entry
    }

    private func markDirty(_ id: WorkspaceID, generation: UInt64, stage: Bool) {
        guard let entry = entries[id] ?? parkedEntries[id], entry.generation == generation else { return }
        // Its next map stages it again (and observes the finish again, whose reads follow from the stage's reply), so
        // its kept stage is never read again: dropped now, a parked row holds no record of a tab that closed.
        if stage { (entry.stageFired, entry.kept) = (true, nil) }
        // A batched row's other observation firing on the same change finds it already dirty.
        guard entry.armed else { return }
        entry.armed = false
        entry.lingering = true
        SidebarPerfCounters.add(.rowInvalidations)
        // Nothing draws a parked row: it maps when a pass names it again, and sends no patch before.
        guard !entry.parked else { return scheduleParkedCheck() }
        dirty.insert(id)
        guard !flushScheduled else { return }
        flushScheduled = true
        schedule { [weak self] in self?.flush() }
    }

    /// Runs now the flush and the listing check that wait for the next frame: every row and listing whose observation
    /// fired maps or runs again and is armed. True when there was such work. The frame that was asked for finds nothing.
    /// A test that counts wakes per step settles here, so the count does not depend on how many display frames ran.
    @discardableResult public func settleNow() -> Bool {
        let pending = flushScheduled || listingCheckScheduled
        if flushScheduled { flush() }
        if listingCheckScheduled { checkListings() }
        return pending
    }

    private func flush() {
        // A changed key marks its rows dirty here, for this flush (`flushScheduled` is still set: no second flush).
        for input in sharedInputs.values { input.refresh() }
        flushScheduled = false
        guard !dirty.isEmpty else { return }
        let ids = dirty
        dirty.removeAll(keepingCapacity: true)
        var changed: [SidebarWorkspace] = []
        let runsBefore = SidebarPerfCounters.count(.rowBatchRuns)
        defer { SidebarPerfCounters.raise(.flushSyncCallsMax, to: SidebarPerfCounters.count(.rowBatchRuns) - runsBefore) }
        SidebarPerfCounters.timed {
            let mapped = map(ids.filter { id in entries[id].map { !$0.armed } ?? false })
            SidebarPerfCounters.add(.rowFlushes)
            for (entry, row) in mapped where row != entry.row {
                entry.row = row
                changed.append(row)
            }
            SidebarPerfCounters.add(.rowMapsUnchanged, mapped.count - changed.count)
        }
        if !changed.isEmpty { onChange?(changed) }
    }
}

import CmuxNextCompat
import CmuxNextWakeups
import Observation

/// Read by the structural pass once (``SidebarRowFeed/lists(_:rule:)``); moves when a workspace's listing flips.
@Observable
final class SidebarListingFlips {
    var epoch: UInt64 = 0
}

/// Whether each workspace lists in a window (``SidebarRowFeed/lists(_:rule:)``), kept apart from the structural pass.
///
/// A rule runs in the pass only for a new workspace or one whose records changed since (its reads join that pass
/// once). After that the pass reads one flip counter; each rule runs under its own observation, armed again after
/// each run, and a change it hears runs that one rule on the next flush, waking the pass only when the answer flips.
@MainActor
final class SidebarRowListings {
    @MainActor private final class Listing {
        var value: Bool
        var rule: () -> Bool
        /// What the rule read changed since it last ran: the next pass or check runs it again.
        var stale = false
        /// The rule's observation is armed.
        var armed = false
        /// The armed observation's generation; a callback of an older one is stale.
        var generation: UInt64 = 0
        let cancel = SidebarRowWatchCancel()
        let tracking = SingleArmedTracking()
        /// The pass that last asked.
        var pass: UInt64
        /// No pass asks now and `keeps` held it: a change marks it stale and wakes nothing.
        var parked = false

        init(value: Bool, rule: @escaping () -> Bool, pass: UInt64) {
            self.value = value
            self.rule = rule
            self.pass = pass
        }
    }

    private var listed: [WorkspaceID: Listing] = [:]
    /// The listings no pass asks for now, apart: a pass and its fill walk only the ones they ask for.
    private var parked: [WorkspaceID: Listing] = [:]
    /// Listings the pass ran (new or stale) that `arm(pass:)` observes; listings whose observation fired, for the check.
    private var unarmed: [WorkspaceID] = []
    private var stale: Set<WorkspaceID> = []
    private var checkScheduled = false
    private let flips = SidebarListingFlips()
    private let schedule: SidebarRowFeed.Schedule
    private let keeps: @MainActor (WorkspaceID) -> Bool
    /// A parked listing heard a change (its workspace may have closed): the feed checks its parked rows and listings.
    var onParkedChange: (() -> Void)?

    init(schedule: @escaping SidebarRowFeed.Schedule, keeps: @escaping @MainActor (WorkspaceID) -> Bool) {
        self.schedule = schedule
        self.keeps = keeps
    }

    var hasParked: Bool { !parked.isEmpty }

    /// Whether workspace `id` lists, for pass `pass` (call in the pass: it reads the flip counter).
    func lists(_ id: WorkspaceID, rule: @escaping () -> Bool, pass: UInt64) -> Bool {
        _ = flips.epoch
        if let listing = listed[id] ?? unparked(id) {
            listing.pass = pass
            listing.rule = rule
            guard listing.stale else { return listing.value }
            listing.stale = false
            listing.value = rule()
            if !listing.armed { unarmed.append(id) }
            return listing.value
        }
        let value = rule()
        listed[id] = Listing(value: value, rule: rule, pass: pass)
        unarmed.append(id)
        return value
    }

    /// Forgets the listings the passes ask for (the pass's inputs changed, or the window closed).
    func forgetListed() {
        for listing in listed.values { disarm(listing) }
        listed.removeAll()
        unarmed.removeAll()
        stale.removeAll()
    }

    func forgetParked() {
        for listing in parked.values { disarm(listing) }
        parked.removeAll()
    }

    /// The parked listings whose workspace `keeps` holds no longer are forgotten.
    func dropParkedNotKept() {
        for (id, listing) in parked where !keeps(id) {
            disarm(listing)
            parked[id] = nil
        }
    }

    /// After pass `pass`: parks or forgets the listings it did not ask for (true when it parked one) and observes
    /// the ones it ran.
    func arm(pass: UInt64) -> Bool {
        var parkedNow = false
        for (id, listing) in listed where listing.pass != pass {
            listed[id] = nil
            guard keeps(id) else {
                disarm(listing)
                continue
            }
            (listing.parked, parkedNow) = (true, true)
            stale.remove(id)
            parked[id] = listing
        }
        let ids = unarmed
        unarmed.removeAll(keepingCapacity: true)
        var flipped = false
        for id in ids {
            guard let listing = listed[id], !listing.armed else { continue }
            let value = arm(id, listing)
            if value != listing.value { (listing.value, flipped) = (value, true) }
        }
        if flipped { flips.epoch &+= 1 }
        return parkedNow
    }

    private func unparked(_ id: WorkspaceID) -> Listing? {
        guard let listing = parked.removeValue(forKey: id) else { return nil }
        listing.parked = false
        listed[id] = listing
        return listing
    }

    /// Runs `listing`'s rule under an observation that marks it stale on its next change (one armed at most).
    private func arm(_ id: WorkspaceID, _ listing: Listing) -> Bool {
        disarm(listing)
        listing.armed = true
        listing.stale = false
        let generation = listing.generation
        let cancel = listing.cancel
        let rule = listing.rule
        return listing.tracking.track(shape: []) {
            _ = cancel.epoch
            return rule()
        } onChange: { [weak self] in
            MainDelivery().run { self?.markStale(id, generation: generation) }
        }
    }

    private func disarm(_ listing: Listing) {
        listing.generation &+= 1
        guard listing.armed else { return }
        listing.armed = false
        listing.cancel.epoch &+= 1
    }

    private func markStale(_ id: WorkspaceID, generation: UInt64) {
        guard let listing = listed[id] ?? parked[id], listing.generation == generation else { return }
        listing.armed = false
        listing.stale = true
        // No pass reads a parked listing: the pass that asks again runs its rule (`lists`).
        guard !listing.parked else { onParkedChange?(); return }
        stale.insert(id)
        guard !checkScheduled else { return }
        checkScheduled = true
        schedule { [weak self] in self?.check() }
    }

    /// Runs the stale listings' rules again (a pass may have run them first) and wakes the pass once if one flipped.
    private func check() {
        checkScheduled = false
        let ids = stale
        stale.removeAll(keepingCapacity: true)
        var flipped = false
        for id in ids {
            guard let listing = listed[id], listing.stale else { continue }
            let value = arm(id, listing)
            if value != listing.value { (listing.value, flipped) = (value, true) }
        }
        if flipped { flips.epoch &+= 1 }
    }
}

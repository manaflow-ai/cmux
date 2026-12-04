import CmuxNextCompat
import CmuxNextWakeups
import Observation

/// Read by the structural pass once (``SidebarRowFeed/lists(_:rule:)``); moves when a workspace's listing flips.
@Observable
final class SidebarListingFlips {
    var epoch: UInt64 = 0
}

/// Whether each workspace lists (`lists(_:rule:)`), observed apart from the structural pass and from its row: a rule
/// runs again only when what it read changed, and the pass wakes only when an answer flips.
extension SidebarRowFeed {
    /// Whether one workspace lists (``lists(_:rule:)``), observed apart from the structural pass.
    @MainActor final class Listing {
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

    /// Whether workspace `id` lists, by `rule`, for the structural pass. `rule` reads the workspace's own records (its
    /// tabs: a window's Home that the Home item shows, a chat whose session ended), and the pass must not: it walks
    /// every workspace, so a change inside ONE workspace (a tab opened, Cmd-N's first tab replacing its stand-in) ran
    /// the whole pass again (SIDEBAR ROWS STATUS 15571 cause b). The pass reads one flip counter here instead. The
    /// rule runs in the pass only for a new workspace or one whose space shows again (its reads join that pass);
    /// `fill` observes it apart, and a change it hears runs that one rule in the listing check that the change
    /// schedules (`markStale`, then `checkListings`), waking the pass only when the answer flips.
    ///
    /// A listed workspace whose records changed keeps its last answer here until that check runs it: a rule run inside
    /// the pass put the workspace's records in the pass's observation, which stays armed until one of its values
    /// changes, so the next change inside that one workspace (a split, a pane's first tab) ran the pass over every
    /// workspace again.
    public func lists(_ id: WorkspaceID, rule: @escaping () -> Bool) -> Bool {
        _ = listingFlips.epoch
        if let listing = listings[id] {
            listing.pass = pass
            listing.rule = rule
            return listing.value // a stale one: its check is scheduled (`markStale`), and a flip wakes the pass
        }
        if let listing = unparkedListing(id) {
            listing.pass = pass
            listing.rule = rule
            guard listing.stale else { return listing.value }
            listing.stale = false
            listing.value = rule()
            if !listing.armed { unarmedListings.append(id) }
            return listing.value
        }
        let value = rule()
        listings[id] = Listing(value: value, rule: rule, pass: pass)
        unarmedListings.append(id)
        return value
    }

    /// Parks or forgets the listings the last pass did not ask for (true when it parked one) and observes the ones
    /// it ran.
    func armListings() -> Bool {
        var parkedNow = false
        for (id, listing) in listings where listing.pass != pass {
            listings[id] = nil
            guard keeps(id) else {
                disarm(listing)
                continue
            }
            (listing.parked, parkedNow) = (true, true)
            staleListings.remove(id)
            parkedListings[id] = listing
        }
        let ids = unarmedListings
        unarmedListings.removeAll(keepingCapacity: true)
        var flipped = false
        for id in ids {
            guard let listing = listings[id], !listing.armed else { continue }
            let value = arm(id, listing)
            if value != listing.value { (listing.value, flipped) = (value, true) }
        }
        if flipped { listingFlips.epoch &+= 1 }
        return parkedNow
    }

    func unparkedListing(_ id: WorkspaceID) -> Listing? {
        guard let listing = parkedListings.removeValue(forKey: id) else { return nil }
        listing.parked = false
        listings[id] = listing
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

    func disarm(_ listing: Listing) {
        listing.generation &+= 1
        guard listing.armed else { return }
        listing.armed = false
        listing.cancel.epoch &+= 1
    }

    private func markStale(_ id: WorkspaceID, generation: UInt64) {
        guard let listing = listings[id] ?? parkedListings[id], listing.generation == generation else { return }
        listing.armed = false
        listing.stale = true
        // No pass reads a parked listing: the pass that asks again runs its rule (`lists`).
        guard !listing.parked else { return scheduleParkedCheck() }
        staleListings.insert(id)
        guard !listingCheckScheduled else { return }
        listingCheckScheduled = true
        schedule { [weak self] in self?.checkListings() }
    }

    /// Runs the stale listings' rules again (a pass may have run them first) and wakes the pass once if one flipped.
    func checkListings() {
        listingCheckScheduled = false
        let ids = staleListings
        staleListings.removeAll(keepingCapacity: true)
        var flipped = false
        for id in ids {
            guard let listing = listings[id], listing.stale else { continue }
            let value = arm(id, listing)
            if value != listing.value { (listing.value, flipped) = (value, true) }
        }
        if flipped { listingFlips.epoch &+= 1 }
    }
}

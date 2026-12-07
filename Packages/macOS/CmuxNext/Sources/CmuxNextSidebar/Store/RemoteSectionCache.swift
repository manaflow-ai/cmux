import CmuxNextWakeups
import Observation

/// Moves when one cached machine's sections go stale: the rows pass reads it once, not every machine's records.
@Observable
private final class RemoteSectionRevision {
    var value: UInt64 = 0
}

/// Written to fire (and so drop) a slot's armed observation before it is armed again.
@Observable
private final class RemoteSectionCancel {
    var epoch: UInt64 = 0
}

/// The rows pass's sections of each remote machine (Cloud, SSH, server), each observed on its own (hang-watch
/// 0f505ea121, hq#42807). The pass walked and observed every machine's workspaces on every run: at 176 machines each
/// run armed one observation over thousands of registrars (`SidebarSameTurn.observe` -> `SingleArmedTracking.track`
/// -> `ObservationRegistrar.registerTracking`), 2.5 to 3.4 s main-thread hangs on Leo's NIGHTLY (2026-11-29: "everything
/// is lagging"). A machine's slot maps its sections once and keeps them until something it read changes (its own
/// observation) or a by-value input changes (`key`, the feed's inputs); the pass observes one revision, so a run
/// costs the machines that changed, not all of them.
///
/// A slot that went stale maps again before the pass, outside its tracking (``refresh(feed:)``, which
/// `SidebarSameTurn` runs ahead of the rows pass): a slot mapped inside the pass arms its reads twice, once in its own
/// observation and once in the pass's (nested tracking merges into the outer one). When an input every machine reads
/// changes (the sidebar document, the personal order, the local icon), every slot goes stale and the pass would arm
/// every machine twice; mapped before it, the pass arms the revision only. A new machine, or every machine when `key`
/// or the feed's inputs changed (a space switch, a mute), maps inside the pass with no observation of its own: the
/// pass's tracking holds its reads once, as the walk did, and the slot stays stale, so the next run's `refresh` maps
/// it under its own observation, outside the pass. No run arms a machine's reads twice.
///
/// Reuse names the slot's rows and listings to the feed again (`SidebarRowFeed.renew`), so `fill` keeps them and
/// patches any row mapped since. A slot whose rows the feed forgot, or whose listing went stale or flipped, maps again.
/// A pass starts with its first machine (the feed's pass number moved); a machine the last pass did not ask for (it
/// left the registry) drops its slot then.
@MainActor public final class RemoteSectionCache {
    /// The cache as one rows pass uses it: its feed (which holds the cache), and the pass's inputs the rows' makes capture (the chief faces).
    public struct Use {
        let feed: SidebarRowFeed
        let context: AnyHashable
        var cache: RemoteSectionCache { feed.remoteSections }

        public init(feed: SidebarRowFeed, context: AnyHashable) {
            (self.feed, self.context) = (feed, context)
        }
    }

    @MainActor private final class Slot {
        var key: AnyHashable
        /// The last map's computation, which ``refresh(feed:)`` runs again when the slot went stale. It holds what it
        /// maps (the daemon, its header's owner), whose identities are in `key`, so they are not freed and reused.
        var compute: (() -> [SidebarSection])?
        var sections: [SidebarSection] = []
        var renewal = SidebarRowFeed.Renewal()
        var stale = true
        var armed = false
        var generation: UInt64 = 0
        let cancel = RemoteSectionCancel()

        init(key: AnyHashable) { self.key = key }
    }

    private let revision = RemoteSectionRevision()
    private var slots: [String: Slot] = [:]
    private var seen: Set<String> = []
    private var pass: UInt64?
    /// Whether the coming pass runs tracked (set by `refresh`). An untracked pass (`syncNow` while the pass's
    /// registration is armed) hears nothing of what it reads, so a slot it maps arms its own observation there.
    private var passTracked = true
    /// Maps inside a pass, maps before it (``refresh(feed:)``), and reuses, since the cache was made (tests).
    public private(set) var computations = 0, refreshes = 0, reuses = 0
    public var count: Int { slots.count }

    public init() {}

    /// Machine `machine`'s sections: `compute` in place without a cache (`use` nil: the snapshot seed, the swipe
    /// pages' spaces), else the slot's while nothing it read changed and `key` (with `use`'s context) is the same.
    public static func sections(_ use: Use?, machine: String, key: [AnyHashable], compute: @escaping () -> [SidebarSection]) -> [SidebarSection] {
        guard let use else { return compute() }
        return use.cache.sections(machine: machine, key: AnyHashable(key + [use.context]), feed: use.feed, compute: compute)
    }

    /// Starts a rows pass's use of the cache before its first machine, and drops the slots (and their observations) of
    /// the machines not in `present`, the pass's remote machines: one that left goes in this pass, even the last one.
    public static func start(_ use: Use?, machines present: Set<String>) {
        guard let use else { return }
        let cache = use.cache
        if cache.pass != use.feed.passNumber { cache.begin(feed: use.feed) }
        for (id, slot) in cache.slots where !present.contains(id) {
            cache.disarm(slot)
            cache.slots[id] = nil
        }
    }

    /// Maps every stale slot again under its own observation, with the computation of its last map. Call before the
    /// rows pass and outside its tracking (`SidebarSameTurn.observe`'s `prepare`), after the writes that made the
    /// slots stale. The pass then reuses each slot whose `key` still holds; one whose key changed maps in the pass.
    public func refresh(feed: SidebarRowFeed, passTracked: Bool = true) {
        self.passTracked = passTracked
        for (machine, slot) in slots where slot.stale {
            guard let compute = slot.compute else { continue }
            refreshes += 1
            map(slot, machine: machine, feed: feed, compute: compute)
        }
    }

    func sections(machine: String, key: AnyHashable, feed: SidebarRowFeed, compute: @escaping () -> [SidebarSection]) -> [SidebarSection] {
        if pass != feed.passNumber { begin(feed: feed) }
        seen.insert(machine)
        if let slot = slots[machine], !slot.stale, slot.key == key, feed.renew(slot.renewal) {
            reuses += 1
            return slot.sections
        }
        computations += 1
        let slot = slots[machine] ?? Slot(key: key)
        slots[machine] = slot
        guard passTracked else {
            // An untracked pass: nothing would hear this machine change, so it maps under its own observation (no
            // outer tracking merges it, so its reads arm once).
            slot.key = key
            slot.compute = compute
            map(slot, machine: machine, feed: feed, compute: compute)
            return slot.sections
        }
        // Inside the pass's tracking: no observation of its own (it would arm the reads a second time). The pass's
        // tracking hears a change of what it read; the next run maps it before the pass, under its own.
        disarm(slot)
        let (sections, renewal) = feed.recording(compute)
        (slot.key, slot.compute, slot.sections, slot.renewal, slot.stale) = (key, compute, sections, renewal, true)
        return sections
    }

    /// Maps `slot` with `compute` under the slot's own observation (dropping the one it had), outside the pass.
    private func map(_ slot: Slot, machine: String, feed: SidebarRowFeed, compute: @escaping () -> [SidebarSection]) {
        disarm(slot)
        slot.stale = false
        slot.armed = true
        let generation = slot.generation, cancel = slot.cancel
        // observation-allow: one machine's sections under their own registration, which the slot must drop (the cancel epoch) when it maps again for another key; SingleArmedTracking has no way to drop an armed one
        let (sections, renewal) = withObservationTracking {
            _ = cancel.epoch
            return feed.recording(compute)
        } onChange: { [weak self] in
            MainDelivery().run { self?.markStale(machine, generation: generation) }
        }
        (slot.sections, slot.renewal) = (sections, renewal)
    }

    /// Drops every slot and its observation (the window closed: `SidebarRowFeed.reset`). A slot holds its last
    /// computation, which holds the feed's row source: without this the feed would outlive its window.
    func reset() {
        for slot in slots.values { disarm(slot) }
        slots.removeAll()
        seen.removeAll()
        pass = nil
    }

    /// Starts a pass: observes the revision and the listing flips (in the pass's own tracking), forgets every slot when
    /// the feed's by-value inputs changed, and the slots of machines the last pass did not ask for.
    private func begin(feed: SidebarRowFeed) {
        _ = revision.value
        feed.observeListingFlips()
        if feed.passInputsChanged {
            for slot in slots.values { disarm(slot) }
            slots.removeAll()
        } else if pass != nil {
            for (id, slot) in slots where !seen.contains(id) {
                disarm(slot)
                slots[id] = nil
            }
        }
        pass = feed.passNumber
        seen.removeAll(keepingCapacity: true)
    }

    private func markStale(_ machine: String, generation: UInt64) {
        guard let slot = slots[machine], slot.generation == generation, slot.armed else { return }
        slot.armed = false
        slot.stale = true
        revision.value &+= 1
    }

    /// Drops `slot`'s armed observation: the write fires it, and the new generation makes its callback a no-op.
    private func disarm(_ slot: Slot) {
        slot.generation &+= 1
        guard slot.armed else { return }
        slot.armed = false
        slot.cancel.epoch &+= 1
    }
}

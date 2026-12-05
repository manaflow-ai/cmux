public import CmuxNextDaemon
import CmuxNextCompat

/// Search Tabs' agent chat titles (``ControlTabSearchFacts/titles``), kept per workspace between
/// snapshot publishes, like ``ControlWorkspaceInfoCache``'s entries. Each workspace's titles are
/// built inside their own Observation tracking; a change to anything that build read marks that
/// workspace stale and schedules a publish. A publish names the chats of the stale and new
/// workspaces only: before, every publish walked every tab of every workspace and resolved each
/// chat's title under the publisher's tracking, so a tab made in one workspace named the chats of
/// all of them again (ask-bdd706af47).
///
/// The workspace list is read inside its own tracking too, and read again only after it changed; the
/// merged titles change only at the keys of the workspaces built again. So a call after one
/// workspace's change costs that workspace, not a walk or a merge of every workspace.
@MainActor
public final class ControlTabTitleCache {
    private final class Entry {
        let model: WorkspaceModel
        let titles: [String: String]
        let generation: UInt64
        /// The tracking of this build: its wake is counted (`ObservationWakes`) under this instance.
        let tracking: SingleArmedTracking

        init(model: WorkspaceModel, titles: [String: String], generation: UInt64, tracking: SingleArmedTracking) {
            self.model = model
            self.titles = titles
            self.generation = generation
            self.tracking = tracking
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    /// The entry of each live build generation: a fired generation names the one workspace to build again.
    private var owners: [UInt64: ObjectIdentifier] = [:]
    /// The workspaces of the last list read, in order, and the titles merged from them.
    private var order: [ObjectIdentifier] = []
    private var merged: [String: String] = [:]
    /// Two listed workspaces hold the same tab id: every change merges all of them again, in order (a later one wins).
    private var shared = false
    /// The generation of the list read's tracking; nil before the first call.
    private var listGeneration: UInt64?
    private let listTracking = SingleArmedTracking()
    private var nextGeneration: UInt64 = 0
    /// Workspaces whose titles were built (not reused) since the cache was made: tests read the delta of one publish.
    private(set) var builds = 0
    /// Generations whose tracking fired; written inside the mutation.
    private nonisolated let stale = Mutex<Set<UInt64>>([])
    private nonisolated let onStale: @Sendable () -> Void

    /// `onStale` runs synchronously inside the mutation that staled a kept workspace's titles or the list (the
    /// publisher's tracking does not re-read them): it only enqueues the publish, coalesced with every other stale mark
    /// of the batch (``ControlWorkspaceInfoCache/scheduleStale()``). A hop per workspace here ran one publish per
    /// workspace while a CLI read waited (field hang d29608eff0).
    public init(onStale: @escaping @Sendable () -> Void) {
        self.onStale = onStale
    }

    /// The titles of every workspace `list` reads, by tab id, as one walk in order would make them
    /// (a later workspace's title wins a shared id). `list` runs only on the first call and after
    /// what it read changed; `build` makes one workspace's titles and runs only for a workspace
    /// that is new or whose last build read something that changed.
    public func titles(_ list: () -> [WorkspaceModel], build: (WorkspaceModel) -> [String: String]) -> [String: String] {
        let fired = stale.withLock { set in
            defer { set.removeAll() }
            return set
        }
        if listGeneration.map({ fired.contains($0) }) ?? true {
            let generation = advance()
            let models = listTracking.track(shape: [], list, onChange: { [weak self] in self?.fire(generation) })
            listGeneration = generation
            if !order.elementsEqual(models.lazy.map(ObjectIdentifier.init)) { relist(models, build: build) }
        }
        var whole = false
        for generation in fired {
            guard let key = owners[generation], let old = entries[key] else { continue } // a dropped entry's or the list's
            owners[generation] = nil
            let entry = make(old.model, build: build)
            entries[key] = entry
            if shared { whole = true } else { replace(old.titles, with: entry.titles) }
        }
        if whole { remerge() }
        return merged
    }

    /// The list changed (workspaces added, closed, reordered or replaced): drops the entries of workspaces no longer
    /// listed and builds the new ones. Without a shared tab id the merged titles do not depend on the order.
    private func relist(_ models: [WorkspaceModel], build: (WorkspaceModel) -> [String: String]) {
        order = models.map(ObjectIdentifier.init)
        let live = Set(order)
        for (key, entry) in entries where !live.contains(key) {
            entries[key] = nil
            owners[entry.generation] = nil
            if !shared { entry.titles.keys.forEach { merged[$0] = nil } }
        }
        for model in models where entries[ObjectIdentifier(model)]?.model !== model {
            let entry = make(model, build: build)
            entries[ObjectIdentifier(model)] = entry
            if !shared { shared = !insert(entry.titles) }
        }
        if shared { remerge() }
    }

    /// One workspace's titles went from `old` to `new`; with no shared id `old`'s keys are that workspace's alone.
    private func replace(_ old: [String: String], with new: [String: String]) {
        old.keys.forEach { merged[$0] = nil }
        if !insert(new) { remerge() }
    }

    /// Adds `titles` to the merged titles; false when one of their ids is another workspace's (a shared id).
    private func insert(_ titles: [String: String]) -> Bool {
        for (id, title) in titles {
            guard merged.updateValue(title, forKey: id) == nil else { return false }
        }
        return true
    }

    /// Merges every listed workspace's titles in order (a later workspace wins a shared id) and notes whether one is shared.
    private func remerge() {
        var titles: [String: String] = [:], collided = false
        for key in order {
            for (id, title) in entries[key]?.titles ?? [:] {
                if titles.updateValue(title, forKey: id) != nil { collided = true }
            }
        }
        (merged, shared) = (titles, collided)
    }

    private func advance() -> UInt64 {
        nextGeneration &+= 1
        return nextGeneration
    }

    /// Marks `generation` stale and schedules the publish. Runs synchronously inside the mutation.
    private nonisolated func fire(_ generation: UInt64) {
        stale.withLock { _ = $0.insert(generation) }
        onStale()
    }

    private func make(_ model: WorkspaceModel, build: (WorkspaceModel) -> [String: String]) -> Entry {
        builds += 1
        let generation = advance()
        // One tracking per build, through the counted wrapper: a change that stales many workspaces' titles shows in
        // a wake count as one wake per workspace (ActionWakesDoNotGrowWithSessionTests).
        let tracking = SingleArmedTracking()
        let titles = tracking.track(shape: []) { build(model) } onChange: { [weak self] in self?.fire(generation) }
        owners[generation] = ObjectIdentifier(model)
        return Entry(model: model, titles: titles, generation: generation, tracking: tracking)
    }
}

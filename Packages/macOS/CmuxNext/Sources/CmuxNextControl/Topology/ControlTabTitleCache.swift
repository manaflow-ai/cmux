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
/// When the caller passes the list as a closure, the workspace list is read inside its own tracking too, and read
/// again only after it changed; the merged titles change only at the keys of the workspaces built again. So a call
/// after one workspace's change costs that workspace, not a walk or a merge of every workspace.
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
    /// Live tracking generation -> its workspace key, so a single stale workspace is located in O(1).
    private var ownerByGeneration: [UInt64: ObjectIdentifier] = [:]
    /// The workspaces of the last call, in order, and the titles merged from them.
    private var order: [ObjectIdentifier] = []
    private var merged: [String: String] = [:]
    /// Owning workspace of each unique tab id in ``merged`` (and last winner for ids in ``sharedKeys``).
    private var keyOwner: [String: ObjectIdentifier] = [:]
    /// Tab ids present in two or more distinct live workspaces; empty in the normal unique-id case.
    /// Any edit touching a shared id falls back to ``rebuildMerged()`` so the later workspace always wins.
    private var sharedKeys: Set<String> = []
    /// The generation of the list read's tracking; nil before the first call that passes a list to read.
    private var listGeneration: UInt64?
    private let listTracking = SingleArmedTracking()
    private var nextGeneration: UInt64 = 0
    /// Generations whose tracking fired; written inside the mutation.
    private nonisolated let stale = Mutex<Set<UInt64>>([])
    private nonisolated let onStale: @Sendable () -> Void
    /// Full merges of ``merged`` across all entries since creation (tests verify O(1) incremental patches).
    private(set) var fullRebuilds = 0
    /// Workspace `build` calls since creation (tests verify only stale or new workspaces recompute).
    private(set) var workspaceBuilds = 0
    /// Individual tab-id insertions, updates and evictions applied incrementally to ``merged`` (tests).
    private(set) var incrementalKeyUpdates = 0
    /// Workspaces whose titles were built (not reused) since the cache was made: tests read the delta of one publish.
    var builds: Int { workspaceBuilds }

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
        let fired = takeFired()
        guard listGeneration.map({ fired.contains($0) }) ?? true else { return patch(fired, build: build) }
        let generation = advance()
        let workspaces = listTracking.track(shape: [], list, onChange: { [weak self] in self?.fire(generation) })
        listGeneration = generation
        return update(workspaces, fired: fired, build: build)
    }

    /// The titles of every workspace of `workspaces`, by tab id, as one walk in order would make
    /// them (a later workspace's title wins a shared id). `build` makes one workspace's; it runs
    /// only for a workspace that is new or whose last build read something that changed.
    /// When the workspace list is unchanged (or changes without shared tab ids), only the stale,
    /// added or removed workspaces' keys are patched in ``merged`` instead of re-merging every entry.
    public func titles(_ workspaces: [WorkspaceModel], build: (WorkspaceModel) -> [String: String]) -> [String: String] {
        update(workspaces, fired: takeFired(), build: build)
    }

    private func takeFired() -> Set<UInt64> {
        stale.withLock { set in
            defer { set.removeAll() }
            return set
        }
    }

    /// The list is `workspaces`: patches the stale workspaces when its order is the last one, else lists it again.
    private func update(_ workspaces: [WorkspaceModel], fired: Set<UInt64>,
                        build: (WorkspaceModel) -> [String: String]) -> [String: String] {
        let orderChanged = order.count != workspaces.count
            || !order.elementsEqual(workspaces.lazy.map(ObjectIdentifier.init))
        guard orderChanged else { return patch(fired, build: build) }

        let wasEmpty = entries.isEmpty
        var nextOrder: [ObjectIdentifier] = []
        nextOrder.reserveCapacity(workspaces.count)
        var seen: Set<ObjectIdentifier> = []
        seen.reserveCapacity(workspaces.count)
        var diffs: [(key: ObjectIdentifier, old: [String: String], new: [String: String])] = []
        for model in workspaces {
            let key = ObjectIdentifier(model)
            nextOrder.append(key)
            guard seen.insert(key).inserted else { continue }
            if let existing = entries[key], existing.model === model {
                guard fired.contains(existing.generation) else { continue }
                ownerByGeneration.removeValue(forKey: existing.generation)
                let fresh = make(model, build: build)
                entries[key] = fresh
                ownerByGeneration[fresh.generation] = key
                if !wasEmpty, fresh.titles != existing.titles {
                    diffs.append((key, existing.titles, fresh.titles))
                }
            } else {
                let old = entries[key]
                if let old { ownerByGeneration.removeValue(forKey: old.generation) }
                let fresh = make(model, build: build)
                entries[key] = fresh
                ownerByGeneration[fresh.generation] = key
                let oldTitles = old?.titles ?? [:]
                if !wasEmpty, fresh.titles != oldTitles {
                    diffs.append((key, oldTitles, fresh.titles))
                }
            }
        }
        if entries.count != seen.count {
            for key in Array(entries.keys) where !seen.contains(key) {
                guard let removed = entries.removeValue(forKey: key) else { continue }
                ownerByGeneration.removeValue(forKey: removed.generation)
                if !wasEmpty, !removed.titles.isEmpty {
                    diffs.append((key, removed.titles, [:]))
                }
            }
        }
        order = nextOrder
        if wasEmpty || !sharedKeys.isEmpty {
            rebuildMerged()
        } else if !diffs.isEmpty {
            apply(diffs)
        }
        return merged
    }

    /// The list did not change: builds the stale workspaces again (found by their generations) and patches their keys.
    private func patch(_ fired: Set<UInt64>, build: (WorkspaceModel) -> [String: String]) -> [String: String] {
        guard !fired.isEmpty else { return merged }
        var diffs: [(key: ObjectIdentifier, old: [String: String], new: [String: String])] = []
        for generation in fired {
            guard let key = ownerByGeneration.removeValue(forKey: generation),
                  let old = entries[key] else { continue } // a dropped entry's or the list's
            let fresh = make(old.model, build: build)
            entries[key] = fresh
            ownerByGeneration[fresh.generation] = key
            if fresh.titles != old.titles {
                diffs.append((key, old.titles, fresh.titles))
            }
        }
        if !diffs.isEmpty { apply(diffs) }
        return merged
    }

    private func apply(_ diffs: [(key: ObjectIdentifier, old: [String: String], new: [String: String])]) {
        // Evict removed keys first so a tab moving between two stale workspaces in the same batch
        // does not appear as a shared-id collision.
        for diff in diffs {
            let newTitles: [String: String] = diff.new
            for tabID in diff.old.keys where newTitles[tabID] == nil {
                guard !sharedKeys.contains(tabID) else {
                    rebuildMerged()
                    return
                }
                merged.removeValue(forKey: tabID)
                keyOwner.removeValue(forKey: tabID)
                incrementalKeyUpdates += 1
            }
        }
        for diff in diffs {
            let previousTitles: [String: String] = diff.old
            for (tabID, title) in diff.new where previousTitles[tabID] != title {
                guard !sharedKeys.contains(tabID) else {
                    rebuildMerged()
                    return
                }
                if let existing = keyOwner[tabID], existing != diff.key {
                    rebuildMerged()
                    return
                }
                merged[tabID] = title
                keyOwner[tabID] = diff.key
                incrementalKeyUpdates += 1
            }
        }
    }

    private func rebuildMerged() {
        fullRebuilds += 1
        merged.removeAll(keepingCapacity: true)
        keyOwner.removeAll(keepingCapacity: true)
        sharedKeys.removeAll(keepingCapacity: true)
        for key in order {
            guard let entry = entries[key] else { continue }
            for (tabID, title) in entry.titles {
                if let previous = keyOwner.updateValue(key, forKey: tabID), previous != key {
                    sharedKeys.insert(tabID)
                }
                merged[tabID] = title
            }
        }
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
        workspaceBuilds += 1
        let generation = advance()
        // One tracking per build, through the counted wrapper: a change that stales many workspaces' titles shows in
        // a wake count as one wake per workspace (ActionWakesDoNotGrowWithSessionTests).
        let tracking = SingleArmedTracking()
        let titles = tracking.track(shape: []) { build(model) } onChange: { [weak self] in self?.fire(generation) }
        return Entry(model: model, titles: titles, generation: generation, tracking: tracking)
    }
}

import CmuxNextCompat
import CmuxNextDaemon
import Foundation

extension AgentPaneLinkPlaces {
    func startLazyFollow(stores: @escaping @MainActor () -> [(store: DaemonStore, host: String?)]?, titles: Titles) {
        watch?.cancel(); watch = nil
        observed?.cancelAll(); observed = nil
        busTokens.removeAll()
        lazyHostsByStore.removeAll()
        lazyCachedPlaces.removeAll()
        lazySliceIndex.removeAll()
        self.titles = titles
        self.lazyStores = stores
        followGeneration &+= 1
        let generation = followGeneration
        lazyDirty = true
        watch = Task { [weak self] in
            for await trigger in ObservationStream({ ObservationTrigger(stores()) }) {
                guard let self, self.followGeneration == generation, let current = trigger.value else {
                    self?.busTokens.removeAll()
                    self?.lazyCachedPlaces.removeAll()
                    return
                }
                self.rebindLazyBuses(current, generation: generation)
            }
        }
    }

    func rebindLazyBuses(_ current: [(store: DaemonStore, host: String?)], generation: UInt64) {
        let keep = Set(current.map { ObjectIdentifier($0.store) })
        for key in Array(busTokens.keys) where !keep.contains(key) {
            busTokens[key] = nil
            lazyHostsByStore[key] = nil
        }
        var hostsChanged = false
        for entry in current {
            let key = ObjectIdentifier(entry.store)
            if lazyHostsByStore[key] != entry.host {
                lazyHostsByStore[key] = entry.host
                hostsChanged = true
            }
            if busTokens[key] == nil {
                busTokens[key] = entry.store.bus.onDeltas { [weak self, weak store = entry.store] batch in
                    guard let self, let store else { return }
                    self.handleLazyDelta(batch, store: store, generation: generation)
                }
            }
        }
        if hostsChanged { lazyCachedPlaces.removeAll(keepingCapacity: true) }
        lazyDirty = true
        if !views.allObjects.isEmpty { refreshLazy(forceRemap: hostsChanged) }
    }

    func handleLazyDelta(_ batch: DaemonDeltaBatch, store: DaemonStore, generation: UInt64) {
        guard generation == followGeneration else { return }
        let storeKey = ObjectIdentifier(store)
        if batch.fullReset {
            for ws in store.workspaces { lazyCachedPlaces[ObjectIdentifier(ws)] = nil }
            lazyDirty = true
            if !views.allObjects.isEmpty { refreshLazy(forceRemap: false) }
            return
        }
        var changedWS = batch.workspacesChanged
        for paneID in batch.panesChanged {
            if let wsID = store.workspaceID(containingPane: paneID) { changedWS.insert(wsID) }
        }
        for tabID in batch.tabsChanged {
            if let wsID = store.workspaceID(containingTab: tabID) { changedWS.insert(wsID) }
        }
        for wsID in changedWS.union(batch.workspacesAdded) {
            if let ws = store.workspace(indexedID: wsID) { lazyCachedPlaces[ObjectIdentifier(ws)] = nil }
        }
        guard !views.allObjects.isEmpty else { lazyDirty = true; return }
        guard !lazyDirty, !batch.touchesWorkspaceList else {
            lazyDirty = true
            refreshLazy(forceRemap: false)
            return
        }
        let host = lazyHostsByStore[storeKey]
        var renamed: [Place] = [], structural = false
        for wsID in changedWS {
            let key = LazyWorkspaceKey(storeID: storeKey, workspaceID: wsID)
            guard let pos = lazySliceIndex[key], slices.indices.contains(pos), listed.indices.contains(pos) else { structural = true; break }
            let ws = listed[pos]
            let next = Self.places(of: ws, host: host, titles: titles), old = slices[pos]
            lazyCachedPlaces[ObjectIdentifier(ws)] = (host, next)
            guard next != old else { continue }
            slices[pos] = next
            if let delta = Self.renamedSlice(from: old, to: next) { renamed.append(contentsOf: delta) } else { structural = true }
        }
        if structural { publish(renamed: nil) } else if !renamed.isEmpty { publish(renamed: renamed) }
    }

    func refreshLazy(forceRemap: Bool = false) {
        lazyDirty = false
        guard let current = lazyStores?() else { return }
        var nextListed: [WorkspaceModel] = [], nextHosts: [ObjectIdentifier: String] = [:], nextSlices: [[Place]] = []
        var nextIndex: [LazyWorkspaceKey: Int] = [:]
        var nextCache: [ObjectIdentifier: (host: String?, places: [Place])] = [:]
        for (store, host) in current {
            let storeKey = ObjectIdentifier(store)
            lazyHostsByStore[storeKey] = host
            for ws in store.workspaces {
                let oid = ObjectIdentifier(ws)
                nextIndex[LazyWorkspaceKey(storeID: storeKey, workspaceID: ws.id)] = nextListed.count
                nextListed.append(ws)
                if let host { nextHosts[oid] = host }
                let places: [Place]
                if !forceRemap, let cached = lazyCachedPlaces[oid], cached.host == host {
                    places = cached.places
                } else {
                    places = Self.places(of: ws, host: host, titles: titles)
                }
                nextCache[oid] = (host, places)
                nextSlices.append(places)
            }
        }
        let renamed = Self.renamed(from: slices, to: nextSlices)
        listed = nextListed; hosts = nextHosts; slices = nextSlices
        lazySliceIndex = nextIndex; lazyCachedPlaces = nextCache
        if let renamed, renamed.isEmpty { return }
        publish(renamed: renamed)
    }
}

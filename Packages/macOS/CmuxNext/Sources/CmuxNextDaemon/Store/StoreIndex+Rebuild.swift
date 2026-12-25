import Foundation

extension StoreIndex {
    /// Indexes `workspaces` only (snapshot apply; the one O(tree) write).
    ///
    /// Pre-sizes every dictionary from a lightweight count pass and inserts the fresh tree in a single
    /// pass without redundant `remove` lookups, per-child parent-set dictionary lookups, or O(workspaces)
    /// wait-cell scans when no readers are waiting.
    mutating func rebuild(_ workspaces: [WorkspaceModel]) {
        let counted = indexedRecords
        let owner = ownerStoreID
        let waits = workspaceResourceWaits
        let hasResourceWaits = waits.count > 0
        let keyedBefore: [ResourceID: WorkspaceModel] = hasResourceWaits ? workspacesByResource : [:]
        let keyWaits = workspaceKeyWaits
        let hasKeyWaits = keyWaits.count > 0
        let keysBefore: [WorkspaceKey: WorkspaceModel] = hasKeyWaits ? workspacesByKey : [:]
        let takenPanes = takenPaneMembership
        // Every tab lookup a reader holds: its answer before the rebuild, compared at the publish.
        let hasTabWaits = tabWaits.count > 0
        if hasTabWaits {
            for lookup in Array(tabWaits.ids) { noteTabLookup(lookup) }
        }
        let (tabCells, tabsBefore) = (tabWaits, tabLookupsBefore)
        // `self = StoreIndex(...)` below drops records that the new snapshot no longer lists;
        // clear their owner before the entries disappear so an old model cannot route through
        // a stale store identity after a close or reconnect.
        if owner != nil, !recordsBySurface.isEmpty {
            for ids in recordsBySurface.values {
                for id in ids {
                    if let tab = entries[id]?.record as? TabModel, tab.storeOwnerID == owner { tab.storeOwnerID = nil }
                }
            }
        }
        self = StoreIndex(ownerStoreID: owner) // its own new cells, which no wait reads: the inserts below touch none of `waits`
        (tabWaits, tabLookupsBefore) = (tabCells, tabsBefore)
        indexedRecords = counted
        takenPaneMembership = takenPanes // the same panes indexed again are no pane list change
        populateFresh(workspaces, hasTabWaits: hasTabWaits)
        workspaceResourceWaits = waits
        if hasResourceWaits {
            for id in Array(waits.ids) where keyedBefore[id] !== workspacesByResource[id] { waits.touch(id) }
        }
        workspaceKeyWaits = keyWaits
        if hasKeyWaits {
            for key in Array(keyWaits.ids) where keysBefore[key] !== workspacesByKey[key] { keyWaits.touch(key) }
        }
        tabOrderChanged = true
    }

    private mutating func populateFresh(_ workspaces: [WorkspaceModel], hasTabWaits: Bool) {
        let workspaceCount = workspaces.count
        guard workspaceCount > 0 else { return }
        var screenCount = 0
        var paneCount = 0
        var tabCount = 0
        var groupCount = 0
        for workspace in workspaces {
            screenCount &+= workspace.screens.count
            for screen in workspace.screens {
                paneCount &+= screen.panes.count
                for pane in screen.panes {
                    tabCount &+= pane.tabs.count
                    groupCount &+= pane.tabGroups.count
                }
            }
        }
        entries.reserveCapacity(workspaceCount + screenCount + paneCount + tabCount)
        workspacesByHandle.reserveCapacity(workspaceCount)
        workspacesByID.reserveCapacity(workspaceCount)
        workspacesByKey.reserveCapacity(workspaceCount)
        workspacesByResource.reserveCapacity(workspaceCount)
        screensByHandle.reserveCapacity(screenCount)
        screensByID.reserveCapacity(screenCount)
        screensByResource.reserveCapacity(screenCount)
        panesByHandle.reserveCapacity(paneCount)
        panesByResource.reserveCapacity(paneCount)
        paneRecordsByID.reserveCapacity(paneCount)
        if groupCount > 0 { tabGroupsByID.reserveCapacity(groupCount) }
        tabsBySurface.reserveCapacity(tabCount)
        recordsBySurface.reserveCapacity(tabCount)
        tabsByID.reserveCapacity(tabCount)
        tabsByTerminal.reserveCapacity(tabCount)
        tabsByResource.reserveCapacity(tabCount)
        tabsByTerminalResource.reserveCapacity(tabCount)
        recordsByTerminalResource.reserveCapacity(tabCount)

        for workspace in workspaces {
            let wsObjID = ObjectIdentifier(workspace)
            let wsID = workspace.id
            workspacesByHandle[workspace.handle] = workspace
            workspacesByID[wsID] = workspace
            if let key = workspace.key { workspacesByKey[key] = workspace }
            if let resource = workspace.resourceID { workspacesByResource[resource] = workspace }
            var wsChildren = Set<ObjectIdentifier>(minimumCapacity: workspace.screens.count)

            for screen in workspace.screens {
                let screenObjID = ObjectIdentifier(screen)
                wsChildren.insert(screenObjID)
                screensByHandle[screen.handle] = screen
                screensByID[screen.id] = screen
                if let resource = screen.resourceID { screensByResource[resource] = screen }
                var screenChildren = Set<ObjectIdentifier>(minimumCapacity: screen.panes.count)

                for pane in screen.panes {
                    let paneObjID = ObjectIdentifier(pane)
                    screenChildren.insert(paneObjID)
                    let paneHandle = pane.handle
                    let paneMem = Self.membership(pane)
                    let paneLocMem = Self.paneMembership(pane, screen: screen.handle, workspace: wsID)
                    tabMembership ^= paneMem
                    paneMembership ^= paneLocMem
                    panesByHandle[paneHandle] = pane
                    if let resource = pane.resourceID { panesByResource[resource] = pane }
                    paneRecordsByID[pane.id, default: []].append(paneObjID)
                    for group in pane.tabGroups { tabGroupsByID[group.id] = group }
                    var paneChildren = Set<ObjectIdentifier>(minimumCapacity: pane.tabs.count)

                    for tab in pane.tabs {
                        let tabObjID = ObjectIdentifier(tab)
                        paneChildren.insert(tabObjID)
                        tab.storeOwnerID = ownerStoreID
                        let surface = tab.surface
                        let tabID = tab.id
                        let terminal = tab.terminalID
                        let resource = tab.resourceID
                        let terminalResource = tab.terminalResourceID
                        let agentSession = tab.agentSession?.session
                        let tabMem = Self.membership(tab, paneHandle)
                        tabMembership ^= tabMem
                        entries.updateValue(Entry(
                            record: tab,
                            keys: .tab(surface: surface, id: tabID, terminal: terminal, resource: resource,
                                       terminalResource: terminalResource, agentSession: agentSession),
                            parent: paneObjID,
                            membership: tabMem
                        ), forKey: tabObjID)
                        if hasTabWaits {
                            noteTabLookups(surface: surface, id: tabID, terminal: terminal, resource: resource,
                                           terminalResource: terminalResource)
                        }
                        if let agentSession { recordsByAgentSession[agentSession, default: []].append(tabObjID) }
                        tabsBySurface[surface] = tab
                        recordsBySurface[surface, default: []].append(tabObjID)
                        tabsByID[tabID] = tab
                        if let terminal { tabsByTerminal[terminal] = tab }
                        if let resource { tabsByResource[resource] = tab }
                        if let terminalResource {
                            tabsByTerminalResource[terminalResource] = tab
                            recordsByTerminalResource[terminalResource, default: []].append(tabObjID)
                        }
                        if Self.isOverlayTab(id: tabID, surface: surface) { provisionalTabCount += 1 }
                    }

                    entries.updateValue(Entry(
                        record: pane,
                        keys: .pane(handle: paneHandle, resource: pane.resourceID, groups: pane.tabGroups),
                        parent: screenObjID,
                        children: paneChildren,
                        membership: paneMem,
                        paneMembership: paneLocMem
                    ), forKey: paneObjID)
                }

                entries.updateValue(Entry(
                    record: screen,
                    keys: .screen(handle: screen.handle, id: screen.id, resource: screen.resourceID),
                    parent: wsObjID,
                    children: screenChildren
                ), forKey: screenObjID)
            }

            entries.updateValue(Entry(
                record: workspace,
                keys: .workspace(handle: workspace.handle, key: workspace.key, id: wsID, resource: workspace.resourceID),
                parent: nil,
                children: wsChildren
            ), forKey: wsObjID)
        }
        indexedRecords &+= workspaceCount + screenCount + paneCount + tabCount
    }
}

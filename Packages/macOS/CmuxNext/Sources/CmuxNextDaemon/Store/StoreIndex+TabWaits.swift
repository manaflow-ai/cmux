/// One lookup of one tab: by its id, its surface, its terminal or a public id.
enum TabLookup: Hashable {
    case id(String)
    case surface(SurfaceID)
    case terminal(TerminalID)
    case resource(ResourceID)
    case terminalResource(ResourceID)
}

/// What a tab lookup answers: the record, and the pane that holds it (by handle: an overlay that makes the same
/// provisional pane again on every restore changes nothing).
struct TabPlace: Equatable {
    var record: ObjectIdentifier?
    var pane: PaneID?
}

/// A lookup of one tab wakes its tracked reader when that tab comes, goes, is another record or sits in another pane,
/// and for nothing else (plans/cmux-next/main-thread-scheduling.md section 3: one observation per item; G4: the store
/// drain costs what changed).
///
/// Before: every lookup of one tab (`DaemonStore.tab(id:)`, `tab(terminal:)`, `pane(holding:)`, ...) read
/// `tabListRevision`, one counter for the session that moves when any tab comes, goes or moves. So one tab opened in
/// one workspace ended every tracking that had looked a tab up, in every workspace: with 1,449 workspaces that one
/// write stood for 0.65 to 1.0 s of the main thread inside the daemon store's drain (hang journal, 2026-12-06).
///
/// Now each lookup reads its own cell (``IDWaitCells``). The index notes a lookup's answer before the first change of
/// it in an apply, only when a reader holds the lookup, and the publish at the apply's end (`publishTabListChange`)
/// touches the lookups whose answer differs: the net change. A record indexed again as it was (a snapshot that applies
/// a workspace again, an overlay lift and restore) wakes none. The cost is O(tabs the apply changed), in any session.
extension StoreIndex {
    /// What `lookup` answers now.
    func tabPlace(_ lookup: TabLookup) -> TabPlace {
        let tab: TabModel? = switch lookup {
        case .id(let id): tabsByID[id]
        case .surface(let surface): tabsBySurface[surface]
        case .terminal(let terminal): tabsByTerminal[terminal]
        case .resource(let resource): tabsByResource[resource]
        case .terminalResource(let resource): tabsByTerminalResource[resource]
        }
        guard let tab else { return TabPlace() }
        return TabPlace(record: ObjectIdentifier(tab), pane: pane(holding: tab)?.handle)
    }

    /// Keeps `lookup`'s answer before it changes, once per publish, when a reader holds it.
    mutating func noteTabLookup(_ lookup: TabLookup) {
        guard tabWaits.holds(lookup), tabLookupsBefore[lookup] == nil else { return }
        tabLookupsBefore[lookup] = tabPlace(lookup)
    }

    mutating func noteTabLookups(surface: SurfaceID, id: String, terminal: TerminalID?, resource: ResourceID?, terminalResource: ResourceID?) {
        guard tabWaits.count > 0 else { return }
        noteTabLookup(.surface(surface))
        noteTabLookup(.id(id))
        if let terminal { noteTabLookup(.terminal(terminal)) }
        if let resource { noteTabLookup(.resource(resource)) }
        if let terminalResource { noteTabLookup(.terminalResource(terminalResource)) }
    }

    /// Wakes the readers of each lookup whose answer changed since the last publish. Returns how many it woke.
    @discardableResult
    mutating func publishTabWaits() -> Int {
        guard !tabLookupsBefore.isEmpty else { return 0 }
        let noted = tabLookupsBefore
        tabLookupsBefore.removeAll(keepingCapacity: true)
        var touched = 0
        for (lookup, before) in noted where tabPlace(lookup) != before {
            tabWaits.touch(lookup)
            touched += 1
        }
        return touched
    }

    /// Drops the cells of lookups that answer nothing (a closed tab's id that something still asked about) once they
    /// are most of the map: each such reader wakes once and reads again. Lookups of listed tabs stay, with no wake.
    mutating func pruneTabWaits(liveTabs: Int) {
        guard tabWaits.count > max(1_024, liveTabs * 8) else { return }
        for lookup in Array(tabWaits.ids) where tabPlace(lookup).record == nil { tabWaits.touch(lookup) }
    }
}

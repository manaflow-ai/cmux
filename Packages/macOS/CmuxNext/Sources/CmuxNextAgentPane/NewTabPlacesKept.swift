import CmuxNextCompat
public import CmuxNextDaemon

/// The bar's rows of every workspace, kept for the app's life: a New Tab page reads its
/// open tabs, other workspaces and folders from here, so its open maps no workspace.
///
/// Each workspace's rows are one item of a feed (``ObservedItemsFeed``): a change maps the workspace that changed
/// and no other, and puts its rows in their place with no pass over the workspaces. A kept row has no icon: the
/// icon of a row is read when a page lists it, for the listed rows only. The app makes one holder, starts it once, and reads a page's lists from it:
///
/// ```swift
/// let kept = NewTabPlacesKept(home: NSHomeDirectory())
/// kept.follow(list: { workspaces }, rows: { rows(of: $0) }, changed: { refreshOpenPages() })
/// let lists = kept.places(current: workspaceID, excluding: pageID, limit: 40, icon: { icon(onMachine: $0, tab: $1) }) { walk() }
/// ```
@MainActor
public final class NewTabPlacesKept {
    /// Every workspace's rows, in the sidebar's order; nil before the feed's first rows.
    public private(set) var rows: [NewTabPlaces.Rows]?
    /// The folders of all kept workspaces, each once, in order. It is built again only when a workspace's own
    /// folders differ, so a read of it does not grow with the session.
    public private(set) var folders: [String] = []

    /// The text of each icon that a read made, by the icon's object: the next read makes no text again for an
    /// icon that did not change. It holds each object, so an id here is never of another object.
    private var icons: [ObjectIdentifier: (object: AnyObject, text: String?)] = [:]
    /// The most icon texts kept; at one more, all go and each next read makes its own again.
    public static let maximumIcons = 512

    private var feed: ObservedItemsFeed<WorkspaceModel, NewTabPlaces.Rows>?
    /// Bus-driven incremental mode (`followBus`): zero per-workspace Tasks; keeps `rows` and `folders`
    /// warm for instant `Cmd+T` New Tab open while patching only changed workspaces on bus deltas.
    private var busWatch: Task<Void, Never>?
    private var busTokens: [ObjectIdentifier: DaemonBusToken] = [:]
    private var busRowIndex: [ObjectIdentifier: Int] = [:]
    private var busCachedRows: [ObjectIdentifier: NewTabPlaces.Rows] = [:]
    private var busFolderHolders: [String: Int] = [:]
    private var busFolderIndex: [String: Int] = [:]
    /// The call of `changed` that waits for its turn: the changes of one turn make one call.
    private var announcing: Task<Void, Never>?

    /// One workspace as the bar reads it, for the rows that the app keeps; a test gives one that counts its calls.
    public let source: @MainActor (WorkspaceModel) -> NewTabPlaces.Source
    /// This Mac's home folder: `~` in the kept rows, and never a project.
    public let home: String

    /// Creates an empty holder.
    /// - Parameters:
    ///   - home: This Mac's home folder.
    ///   - source: One workspace as the bar reads it.
    public init(home: String, source: @escaping @MainActor (WorkspaceModel) -> NewTabPlaces.Source = { NewTabPlaces.Source($0) }) {
        (self.home, self.source) = (home, source)
    }

    /// One workspace's rows for the bar, with no icon and with its machine: the map reads its workspace's own records only.
    /// - Parameters:
    ///   - workspace: One workspace of the store.
    ///   - machine: The machine that holds it; the icon of a listed row is looked up there.
    public func mapped(_ workspace: WorkspaceModel, machine: String?) -> NewTabPlaces.Rows {
        NewTabPlaces(home: home).rows(source(workspace), machine: machine)
    }

    /// Zero-per-workspace-Task follow driven by ``DaemonEntityBus``: populates `rows` once and
    /// patches only changed workspaces in O(1) on each flushed bus delta (zero `ObservedItems` Tasks).
    public func followBus(stores: @escaping @MainActor @Sendable () -> [DaemonStore]?,
                          rows makeRows: @escaping @MainActor @Sendable (WorkspaceModel) -> NewTabPlaces.Rows?,
                          changed: @escaping @MainActor @Sendable () -> Void) {
        guard busWatch == nil, feed == nil else { return }
        let notify: @MainActor () -> Void = { [weak self] in
            guard let self, self.announcing == nil else { return }
            self.announcing = Task { [weak self] in
                guard let self else { return }
                self.announcing = nil
                changed()
            }
        }
        let rebuildAll: @MainActor ([DaemonStore], Bool) -> Void = { [weak self] list, forceRemap in
            guard let self else { return }
            let all = list.flatMap(\.workspaces)
            var nextIndex: [ObjectIdentifier: Int] = [:]
            nextIndex.reserveCapacity(all.count)
            var nextCache: [ObjectIdentifier: NewTabPlaces.Rows] = [:]
            nextCache.reserveCapacity(all.count)
            var built: [NewTabPlaces.Rows] = []
            built.reserveCapacity(all.count)
            for ws in all {
                let oid = ObjectIdentifier(ws)
                let mapped: NewTabPlaces.Rows?
                if !forceRemap, let cached = self.busCachedRows[oid] {
                    mapped = cached
                } else {
                    mapped = makeRows(ws)
                }
                guard let mapped else { continue }
                nextIndex[oid] = built.count
                nextCache[oid] = mapped
                built.append(mapped)
            }
            self.busRowIndex = nextIndex
            self.busCachedRows = nextCache
            self.keep(built)
            self.rebuildBusFolderHolders(built)
            notify()
        }
        busWatch = Task { [weak self] in
            for await trigger in ObservationStream({ ObservationTrigger(stores()) }) {
                guard let self, let list = trigger.value else {
                    self?.busTokens.removeAll()
                    self?.busCachedRows.removeAll()
                    return
                }
                let keepIDs = Set(list.map(ObjectIdentifier.init))
                for key in Array(self.busTokens.keys) where !keepIDs.contains(key) { self.busTokens[key] = nil }
                for store in list {
                    let key = ObjectIdentifier(store)
                    guard self.busTokens[key] == nil else { continue }
                    self.busTokens[key] = store.bus.onDeltas { [weak self, weak store] batch in
                        guard let self, let store else { return }
                        if batch.fullReset {
                            if let current = stores() { rebuildAll(current, true) }
                            return
                        }
                        if batch.touchesWorkspaceList {
                            // Remap ONLY added/changed workspaces; reuse cached rows for all untouched workspaces.
                            for wsID in batch.workspacesChanged.union(batch.workspacesAdded) {
                                if let ws = store.workspace(indexedID: wsID) {
                                    self.busCachedRows[ObjectIdentifier(ws)] = nil
                                }
                            }
                            if let current = stores() { rebuildAll(current, false) }
                            return
                        }
                        var anyChanged = false
                        for wsID in batch.workspacesChanged {
                            guard let ws = store.workspace(indexedID: wsID) else { continue }
                            let oid = ObjectIdentifier(ws)
                            guard let pos = self.busRowIndex[oid],
                                  self.rows?.indices.contains(pos) == true,
                                  let old = self.rows?[pos],
                                  let next = makeRows(ws),
                                  old != next else { continue }
                            self.rows?[pos] = next
                            self.busCachedRows[oid] = next
                            if old.folders != next.folders { self.patchBusFolders(old: old.folders, new: next.folders) }
                            anyChanged = true
                        }
                        if anyChanged { notify() }
                    }
                }
                rebuildAll(list, false)
            }
        }
    }

    private func rebuildBusFolderHolders(_ all: [NewTabPlaces.Rows]) {
        busFolderHolders.removeAll(keepingCapacity: true)
        busFolderIndex.removeAll(keepingCapacity: true)
        for row in all { for f in row.folders { busFolderHolders[f, default: 0] += 1 } }
        for (i, f) in folders.enumerated() { busFolderIndex[f] = i }
    }

    private func patchBusFolders(old: [String], new: [String]) {
        let oldSet = Set(old), newSet = Set(new)
        for gone in oldSet.subtracting(newSet) {
            guard let c = busFolderHolders[gone] else { continue }
            if c > 1 { busFolderHolders[gone] = c - 1; continue }
            busFolderHolders[gone] = nil
            guard let pos = busFolderIndex.removeValue(forKey: gone), pos < folders.count else { continue }
            let last = folders.removeLast()
            if pos < folders.count { folders[pos] = last; busFolderIndex[last] = pos }
        }
        for came in newSet.subtracting(oldSet) {
            let c = busFolderHolders[came] ?? 0
            busFolderHolders[came] = c + 1
            if c == 0, busFolderIndex[came] == nil { busFolderIndex[came] = folders.count; folders.append(came) }
        }
    }

    /// Starts following the workspaces (once), for the app's life: their rows are kept from the first ones on.
    /// - Parameters:
    ///   - list: Every workspace, in the sidebar's order.
    ///   - rows: One workspace's rows. It runs for each workspace once, then for a workspace that changed.
    ///   - changed: Runs after the kept rows changed, the first ones included: once for the changes of one turn.
    public func follow(list: @escaping @MainActor @Sendable () -> [WorkspaceModel]?,
                       rows: @escaping @MainActor @Sendable (WorkspaceModel) -> NewTabPlaces.Rows?,
                       changed: @escaping @MainActor @Sendable () -> Void) {
        guard feed == nil else { return }
        // By object: two machines' workspaces may share an id (`handle:<n>` without the registry).
        let feed = ObservedItemsFeed<WorkspaceModel, NewTabPlaces.Rows>(
            list: list, id: { "\(ObjectIdentifier($0))" }, item: rows,
            update: { [weak self] update in
                guard let self else { return }
                self.take(update)
                guard self.announcing == nil else { return }
                // task-owner: one call of `changed` for the kept rows' changes of one turn; it ends at that call.
                self.announcing = Task { [weak self] in
                    guard let self else { return }
                    self.announcing = nil
                    changed()
                }
            })
        self.feed = feed
        feed.start()
    }

    /// Takes what the feed's rows became: every workspace's rows after a pass over the list, or the rows of the
    /// one workspace that changed, in their place. The folders are joined again only when a workspace's own
    /// folders changed.
    private func take(_ update: ObservedItemsFeed<WorkspaceModel, NewTabPlaces.Rows>.Update) {
        switch update {
        case .items(let all):
            keep(all)
        case .item(let change):
            guard rows?.indices.contains(change.position) == true, rows?[change.position] == change.old else {
                // The kept rows are not the feed's (a test gave its own): take the feed's rows whole.
                if let whole = feed?.observedItems { keep(whole) }
                return
            }
            rows?[change.position] = change.new
            guard change.old.folders != change.new.folders else { return }
            let all = rows ?? []
            ObservationWork.visited(all.count, "NewTabPlacesKept.join")
            folders = NewTabPlaces.folders(all)
        }
    }

    /// The text of `object`, an icon: `make`'s result at the first call for this object, then the kept one.
    /// - Parameters:
    ///   - object: The icon's object; the same icon is the same object.
    ///   - make: The icon as the text that a page reads (a `data:` URL).
    public func icon(_ object: AnyObject, make: () -> String?) -> String? {
        let id = ObjectIdentifier(object)
        if let kept = icons[id] { return kept.text }
        if icons.count >= Self.maximumIcons { icons.removeAll(keepingCapacity: true) }
        // A nil answer is not kept: an icon still encoding off the main thread (`PNGDataURLCache`) answers nil
        // first, and the next build after it lands asks again.
        guard let text = make() else { return nil }
        icons[id] = (object, text)
        return text
    }

    /// Takes the feed's rows (``follow(list:rows:changed:)`` calls it; a test may).
    /// - Parameter rows: Every workspace's rows, in the sidebar's order.
    public func keep(_ rows: [NewTabPlaces.Rows]) {
        let before = self.rows
        self.rows = rows
        if let before, before.count == rows.count, !zip(before, rows).contains(where: { $0.folders != $1.folders }) { return }
        folders = NewTabPlaces.folders(rows)
    }

    /// A New Tab page's lists from the kept rows (``NewTabPlaces/listed(_:current:excluding:limit:)``, and the
    /// folders, which have no limit). Before the feed's first rows the lists come from `walk`, which maps every
    /// workspace, as each page's open did before the rows were kept. The icons are read here, for the listed browser
    /// rows only.
    /// - Parameters:
    ///   - current: The workspace the page's window shows; it is not suggested.
    ///   - selectedID: The page's own tab, never suggested.
    ///   - limit: The most tab rows and the most workspace rows; nil for every row.
    ///   - icon: `(machine, tab id)`: the favicon of that machine's browser tab, as a `data:` URL.
    ///   - walk: Every workspace's rows, made now.
    public func places(current: String?, excluding selectedID: String?, limit: Int?, icon: (String?, String) -> String?,
                       walk: () -> [NewTabPlaces.Rows])
        -> (tabs: [AgentPaneOmnibar.Tab], workspaces: [AgentPaneOmnibar.Workspace], folders: [String]) {
        let walked = rows == nil ? walk() : nil
        let listed = NewTabPlaces.listed(walked ?? rows ?? [], current: current, excluding: selectedID, limit: limit, icon: icon)
        return (listed.tabs, listed.workspaces, walked.map { NewTabPlaces.folders($0) } ?? folders)
    }
}

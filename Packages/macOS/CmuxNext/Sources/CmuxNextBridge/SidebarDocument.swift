public import CmuxNextDaemon
public import CmuxNextSidebar

/// One app's sidebar document (sidebar-v2, `sidebar-doc-v1`): its own store for the home session, the sections it
/// maps and its view over the machines' daemon stores. The app's composition root builds one and every reader reaches
/// it from there (PATTERNS.md P1): two apps in one process (tests) never share a document.
@MainActor
public final class SidebarDocument {
    /// The home session's store: nil until the app starts it, and on an app whose test set its own layout owner; a
    /// test may set a fixture store.
    public var store: SidebarDocStore?
    /// The document's machine nodes as the daemon-level sections the sidebar maps (one group model per document group).
    public private(set) lazy var docSections = SidebarDocSections(document: { [weak self] in self?.store })
    /// The app's one table of the favicon addresses that open tabs show: the document's link items store them, and the
    /// app's icon questions (a bookmark, a recent page, an omnibar row) read the same table. The app starts it.
    public let openTabFavicons = OpenTabFavicons()
    private let stores: @MainActor () -> [DaemonStore]
    private let machine: @MainActor (String) -> DaemonStore?
    /// The home (local) machine's store, read without building every machine's list (hang 611011b230: `spaces` and
    /// `room` run once per daemon section on every sidebar pass; `stores().first` rebuilt and retained every daemon).
    private let home: @MainActor () -> DaemonStore?

    /// `stores`: every machine's store, the local one first; `machine`: the store of a machine id; `home`: the local
    /// store (defaults to the first of `stores`; the app passes its local daemon's store so no read builds the list).
    public init(stores: @escaping @MainActor () -> [DaemonStore], machine: @escaping @MainActor (String) -> DaemonStore?,
                home: (@MainActor () -> DaemonStore?)? = nil) {
        self.stores = stores
        self.machine = machine
        self.home = home ?? { stores().first }
    }

    /// This document over the machines' daemon stores.
    public var docMachines: SidebarDocMachines { SidebarDocMachines(document: { [weak self] in self?.store }, stores: stores, machine: machine) }
    /// The space a window on `profile` filters its pins and groups by: nil on a home daemon without spaces
    /// (`profiles-v1`), whose windows draw everything.
    public func room(_ profile: String?) -> String? { home()?.supportsProfiles == true ? profile : nil }
    /// The drag half for a window on space `room`: what it lists follows the window's space and the spaces that exist.
    public func drag(room: String?) -> SidebarDocDrag? {
        var drag = docMachines.drag()
        drag?.room = self.room(room)
        drag?.spaces = spaces
        return drag
    }
    /// The document is shown: band edits go to it, not to the older layout owner.
    public var isActive: Bool { store.map { $0.isActive && $0.shown != nil } ?? false }
    /// The store while it is shown (`isActive`), else nil.
    public var activeStore: SidebarDocStore? { isActive ? store : nil }
    /// The home session's spaces (`SidebarDocItem.owningRoom`): an item of a space that is gone lists in the default
    /// space. Nil until the home store mirrors its spaces (every stored space counts meanwhile, so none hides at launch).
    public var spaces: Set<String>? {
        guard let profiles = home()?.profiles, !profiles.isEmpty else { return nil }
        return Set(profiles.map(\.id.rawValue))
    }
    /// The document item that places sidebar workspace `id`.
    public func item(workspace id: String) -> String? { docMachines.item(workspace: id) }

    /// The document has applied a change `shown` does not show yet (rebuilt a hop later), and `shown` does not place
    /// `workspace` (of `session`): `sections` would list it after every placed row for that hop. Only while `shown`
    /// lags: a workspace a current projection does not place (its adopt still on the way, or refused) lists its own
    /// row, so a pending row never stands in for it for long.
    /// The document has applied a change its shown projection does not hold yet (it is rebuilt a hop later).
    public var catchingUp: Bool {
        guard let store, store.shown != nil else { return false }
        return store.version != store.shownVersion
    }

    /// Whether `rows` (a window's creates in flight) hold a row placed by the setting that is not drawn (`drawn`):
    /// ``PendingWorkspaceRow/adding(_:to:home:catchingUp:)`` left it out to wait for the window's current row while
    /// the window's rows lag the document. Then the document's applied changes are shown now (as a create's placement
    /// does, `SidebarDocMachines.place`), so a rows pass the window runs in this turn reads the current projection and
    /// draws the row at its slot, not a paced pass later.
    public func catchUp(awaiting rows: [PendingWorkspaceRow], drawn: (String) -> Bool) -> Bool {
        guard PendingWorkspaceRow.awaitAnchor(rows, drawn: drawn) else { return false }
        if catchingUp, let store { store.reshow(live: docMachines.liveRefs()) }
        return true
    }

    public func awaitsPlacement(_ workspace: WorkspaceModel, session: String?) -> Bool {
        guard let store, let shown = store.shown, store.version != store.shownVersion,
              let ref = SidebarDocSections.ref(of: workspace, session: session) else { return false }
        return shown.items[ref] == nil
    }
}

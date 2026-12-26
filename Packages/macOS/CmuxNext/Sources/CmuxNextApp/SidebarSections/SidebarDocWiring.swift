import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBookmarks
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextServer
import CmuxNextSettings
import CmuxNextSidebar
import Foundation

/// The App's half of its sidebar document (`SidebarDocument`, built by AppServices): its bands shown through
/// `SidebarLayoutService.docLayout`, its machine order read by `PersonalSidebar`, and every move (drag, keyboard, pin,
/// section drop) sent as one `sidebar.move`. Without the capability nothing here runs: the older path stays.
extension SidebarDocument {
    /// `daemon`'s sections in the document's order, or nil when the document is not shown.
    func sections(of daemon: DaemonService, room: ProfileID, machines: MachineRegistry) -> [CmuxNextDaemon.SidebarSection]? {
        guard let shown = store?.shown, let session = daemon.store.registryID else { return nil }
        let listed = WindowProfiles.workspaces(of: daemon, in: room, machines: machines)
        // Another of the person's Macs lists as it does there.
        if let own = machines.arrangement(daemon.machineID)?.sections(listed) { return own }
        return docSections.sections(shown, session: session, workspaces: listed,
                                    room: self.room(room.rawValue), spaces: spaces, unplacedOrder: { PersonalSidebar.personalOrder($0, of: daemon, machines: machines, doc: self) })
    }

    /// Builds this app's store and follows its home daemon; once per app (`AppServices.sidebarLayout`'s first read).
    /// `wrapping`: a test seam over the home daemon's document remote (a live-daemon test holds a reply).
    func start(_ services: AppServices, layout: SidebarLayoutService,
               wrapping: @MainActor (any SidebarDocRemote) -> any SidebarDocRemote = { $0 }) {
        let local = services.machines.local, machines = services.machines
        let serves: @MainActor () -> Bool = { local.supports(DaemonCapabilities.sidebarDoc) }
        let store = SidebarDocStore(remote: wrapping(DaemonSidebarDocRemote(connection: { local.connection }, serves: serves)))
        self.store = store
        // A new workspace lists at the daemon's slot until its item comes: below the active window's current one (none on Home: first).
        docSections.newRowsPlace = { [weak services] in
            switch services?.settings?.snapshot.newWorkspacePlacement ?? CmuxConfigSnapshot.newWorkspacePlacementDefault {
            case .top: .first
            case .bottom: .last
            case .afterCurrent: services?.windows.active.flatMap { $0.state.page == nil ? $0.state.workspaceID : nil }.map(SidebarDocSections.NewRowsPlace.below) ?? .first
            }
        }
        store.onRefused = { [weak services] in services?.registry.refuse($0) }
        store.newItemRoom = { [weak services, weak self] in self?.room(services?.windows.active?.state.profileID.rawValue) }
        store.onUndoPending = { [weak services] title in PinUndoStep.filling != nil ? nil : services.flatMap { PinCommands(context: AppActionContext(services: $0)).registerUndo(title: title, nil) } }
        store.onUndoable = { [weak services, weak store] (title: String, origin: AnyObject?, undo: @escaping @MainActor () -> Void) in
            // The inverse runs with its undo step as the origin, so the change it sends fills that step (the redo).
            let inverse: @MainActor () -> Void = { store?.undoOrigin = PinUndoStep.filling; defer { store?.undoOrigin = nil }; undo() }
            if let step = origin as? PinUndoStep, step.awaitsReply { return step.fillPending(title: title, inverse) }
            _ = services.map { PinCommands(context: AppActionContext(services: $0)).registerUndo(title: title, filling: origin as? PinUndoStep) { _ in inverse() } }
        }
        store.onUndoRefused = { origin in (origin as? PinUndoStep)?.abandon() }
        DaemonSidebarDocRemote.follow(local.store.session, into: store)
        // Read once (the daemon owns the document from here on): now, or when the daemon applies its snapshot after this start.
        local.whenLaunchSnapshotSidebarDoc { [weak self, weak store, weak layout] data in
            if let self, let store { self.docMachines.showLaunchSnapshot(data, in: store, connected: { local.connection != nil }, serves: serves) { layout?.docLayout = $0 } }
        }
        // An open tab's favicon address is stored on its link item (each window's rows draw it, `SidebarModel.itemFavicon`).
        // The open tab favicons, by origin (`OpenTabFavicons`, main-thread-scheduling.md section 3, O4): the app's one
        // table, which its icon questions read too (`AppServices.siteFaviconAddress`); started here or by the first of them.
        let openTabs = services.openTabFaviconTable
        SidebarDocMachines.followFavicons(store, revision: { [weak services] in services?.favicons.revision },
                                          byOrigin: { openTabs.byOrigin }, faviconKey: BookmarkURL.faviconKey(for:))
        docMachines.follow(store, connected: { local.connection != nil }, serves: serves, connectedRemotes: {
            Set(machines.remoteDaemons(for: .show).filter { $0.connection != nil }.compactMap(\.store.registryID))
        }, shown: { [weak self] shown in if layout.docLayout != shown { layout.docLayout = shown }; if let shown { SidebarStrayHome.cleanIfReady(shown, active: self?.isActive == true, machines: machines) { _ = try self?.sendLayout($0, over: shown, title: "", undoable: false) } } })
    }

    /// Why band edits are refused now: nil while the document is active (it takes them), else the older owner's reason.
    func layoutUnavailableReason(_ layout: SidebarLayoutService) -> String? {
        isActive ? nil : layout.unavailableReason
    }

    /// Sends band edits (section and item actions) as one document change
    /// while the document is active; false when it is not (the older layout
    /// owner takes them). Throws the refusal for an edit the document has no
    /// op for. `undoable`: a user's change (one undo step titled `title`).
    func sendLayout(_ ops: [SidebarLayoutOp], over layout: SidebarLayoutDocument, title: String, undoable: Bool) throws -> Bool {
        guard let store = activeStore else { return false }
        do {
            try store.send(layout: ops, over: layout, title: title, undoable: undoable)
        } catch let gap as SidebarDocStore.LayoutOpGap {
            throw ActionFailure(message: SidebarSectionStrings.describe(gap))
        } catch let refusal as SidebarDocSendRefusal {
            throw ActionFailure(message: refusal.message)
        }
        return true
    }

    /// Every workspace of `daemon` in the document's order (window membership order), whatever its room; nil off the document path.
    func orderedIDs(of daemon: DaemonService, machines: MachineRegistry) -> [String]? {
        if isActive, let own = machines.arrangement(daemon.machineID)?.sections(daemon.store.workspaces) {
            return own.flatMap(\.workspaces).map(\.id)
        }
        return docSections.orderedIDs(of: daemon.store, unplacedOrder: { PersonalSidebar.personalOrder($0, of: daemon, machines: machines, doc: self) })
    }

    /// Sends a move intent as one document move. False: not a move, or the
    /// document is not active (the older path handles it).
    func handle(_ intent: SidebarIntent, bridge: SidebarBridge, undoable: Bool = true) -> Bool {
        guard docMachines.handle(intent, model: bridge.model, pinTitle: PinStrings.pinWorkspace, unpinTitle: PinStrings.unpinWorkspace,
                                 undoable: undoable, onShownPatched: { bridge.rows.applyDocumentGroupEdit(intent) }) else { return false }
        // A pin is the home daemon's document; the workspace's own daemon (any session) gets the flag too.
        if case let .setPinned(ids, pinned) = intent { WorkspacePinFlags.live(owner: bridge.services.machines.workspace(id:)).mirror(ids.map(\.rawValue), pinned: pinned) }
        return true
    }

    /// A fold, or a change of another Mac's own arrangement: whether `intent` was one of these; it is then done.
    func handleFold(_ intent: SidebarIntent, bridge: SidebarBridge) -> Bool {
        let services = bridge.services
        switch SidebarDocMirror.decide(intent, macs: services.machines.remoteDaemons(for: .show).compactMap { mac in services.machines.arrangement(mac.machineID).map { (mac.machineID, mac.store, $0) } }) {
        case .none: break
        case .fold(let group):
            bridge.rows.edits.foldShown(group, collapsed: bridge.model.group(group)?.isCollapsed != true)
            return true
        case .refuse(let machine):
            services.registry.refuse(JoinedMachine.arrangedThere(services.machines.machineName(machine) ?? machine))
            bridge.resync()
            return true
        }
        // A group's fold is view state: this window shows it now, on that group's rows only, then tells the
        // document (its owner of record) the value. No round trip and no rebuild (state-ownership-DESIGN.md).
        if case let .toggleCollapse(.group(group)) = intent, let doc = activeStore,
           let shown = bridge.model.group(group)?.isCollapsed {
            bridge.rows.edits.foldShown(group, collapsed: !shown)
            doc.setGroupCollapsed(group.rawValue, !shown) { [weak bridge] in bridge?.rows.edits.dropFold(group) }
            return true
        }
        return false
    }
}

import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextSidebar

/// The one writer of a window's sidebar rows (cx-odqn): the live rows (the
/// store's, with the saved seed) with the pending drag edits applied in
/// order. An edit shows at once and leaves when its commands replied and
/// the home store holds their result (read-your-writes), or when they
/// failed, so no live recompute in between (a row's title or activity, the
/// echo of one step of a several-step placement) shows the old or a
/// partial order. A helper beside SidebarBridge (its type is at its size limit).
@MainActor
final class SidebarRows {
    private let model: SidebarModel
    private let document: @MainActor () -> SidebarDocStore?
    private var live: [SidebarRowSection] = []
    /// Where each row of `live` sits, found at the first patch after `live` was set (a patch or a fold moves no row).
    private var livePlaces = SidebarRowSection.RowPlaces()
    /// The sidebar document's `shownChanges` `live` was built at (nil: not from its projection): the creates'
    /// rows that wait for the window's current row wait while `live` is a projection behind (`layoutCatchingUp`).
    private var liveShownAt: UInt64?
    lazy var edits = SidebarRowEdits(model: model, redraw: { [weak self] in self?.show() },
                                             confirmedFold: { [weak self] in self?.setLive($0, collapsed: $1) })
    /// The rows of creates the daemon has not reported yet, at their slots
    /// over the edits (`PendingWorkspaceRows`), and the home workspace.
    private var creating: (rows: [PendingWorkspaceRows.Row], home: String?) = ([], nil)
    /// The band groups this window leaves out (`SidebarDocProjection.bandGroupsNotListedHere`) as last shown:
    /// a move of a workspace to another window changes them with no row of this one (#25776), a space switch too.
    private var elsewhere: Set<String>?
    /// The chats moving to another machine (``ChatMoves``): their rows go to that machine's section, over everything
    /// else here, until the move ends.
    var chatMoves: [SidebarChatMove] = [] {
        didSet { if chatMoves != oldValue { show() } }
    }

    /// Optional transform prepending opt-in sections (identity when off).
    var prependSections: @MainActor ([SidebarRowSection]) -> [SidebarRowSection] = { $0 }
    #if DEBUG
    /// The rows `debug.sidebar_nested_fixture` shows instead of the live ones (nested-groups prototype captures).
    var fixture: [CmuxNextSidebar.SidebarSection]? { didSet { show() } }
    #endif

    /// `document`: the app's own sidebar document store (nil before it starts).
    init(model: SidebarModel, document: @escaping @MainActor () -> SidebarDocStore?) {
        self.model = model
        self.document = document
    }

    /// The layout the sidebar draws: the store's without a stored All chats section (cx-n0i9).
    static func visibleLayout(_ document: SidebarLayoutDocument) -> SidebarLayoutDocument {
        document.withoutChats
    }

    /// The layout `window` draws, the model's (the one rule: its tests compare with it): `visibleLayout` without the band's workspaces another window owns or its space hides, nor another
    /// space's groups and Pinned items (`room`): a new window starts clean. Only on the sidebar document, whose band
    /// moves anchor on a drawn neighbour; the older owner's index ops count the stored layout; the bridge maps back.
    static func visibleLayout(_ services: AppServices, window: WindowState) -> SidebarLayoutDocument {
        let visible = visibleLayout(services.sidebarLayout.document)
        guard services.sidebarDoc.isActive else { return visible }
        return visible.scopedToWindow(ownedElsewhere: bandHides(window: window.id, profile: window.profileID, machines: services.machines,
                                                                 registry: services.windows.registry.value),
                                      room: services.sidebarDoc.room(window.profileID.rawValue), spaces: services.sidebarDoc.spaces)
    }

    /// Whether window `windowID`'s band leaves out the workspace item a layout ref value names: another
    /// window owns the workspace, or the window's space `profile` does not show it
    /// (plans/cmux-next/spaces-overhaul-DESIGN.md rule 1: a pin draws only in its own space, so a click on
    /// it never switches the window's space). A closed workspace has no space and stays.
    static func bandHides(window windowID: String, profile: ProfileID?, machines: MachineRegistry,
                          registry: WindowRegistry) -> (String) -> Bool {
        let refs = WorkspaceLayoutRefs(machines: machines)
        let membership = profile == nil ? nil : WindowProfiles.membership(machines)
        return { value in
            guard let id = refs.workspaceID(for: .workspace(value)) else { return false }
            if let owner = registry.owner(of: id), owner != windowID, !registry.isGuest(id, in: windowID) { return true }
            guard let profile, let membership else { return false }
            return !WindowProfiles.shows(id, profile: profile, machines: machines, membership: membership)
        }
    }

    /// Shows `live` (when given) with the pending edits applied, then the
    /// rows of the creates in flight (`creating`, when given). `unlessShown`: nothing to do when `live` and `creating`
    /// are what the rows show already (patches included), so a structural pass that lists nothing new sets no sections
    /// (sidebar churn: at 400 workspaces each set arranged and compared every row). A changed `elsewhere` shows again.
    /// `shownAt`: the sidebar document's `shownChanges` `live` was built at; a newer one with creates in flight shows
    /// again, since a create waiting for the current row may draw now.
    func show(_ live: [SidebarRowSection]? = nil, shownAt: UInt64? = nil, creating: (rows: [PendingWorkspaceRows.Row], home: String?)? = nil,
              unlessShown: Bool = false, elsewhere: Set<String>? = nil) {
        let sameElsewhere = elsewhere == nil || elsewhere == self.elsewhere
        if let elsewhere { self.elsewhere = elsewhere }
        let reprojected = live != nil && shownAt != liveShownAt && !(creating ?? self.creating).rows.isEmpty
        if live != nil { liveShownAt = shownAt }
        if unlessShown, !reprojected, model.arrangementIsCurrent, let live, let creating, live == self.live, creating == self.creating, sameElsewhere { return }
        if let live { (self.live, livePlaces) = (live, .init()) }
        if let creating { self.creating = creating }
        #if DEBUG
        if let fixture { return model.setSections(fixture) }
        #endif
        var sections = PendingWorkspaceRow.adding(self.creating.rows, to: edits.applying(to: self.live), home: self.creating.home,
                                                   catchingUp: layoutCatchingUp)
        edits.applyFolds(to: &sections)
        // Manual order only (Leo 2026-10-20): a row state shows as a badge; attention order is the Priority view's.
        model.setSections(prependSections(sections))
    }

    /// The live rows are a projection behind the sidebar document (`NewWorkspaceDefaultSlot.layoutCatchingUp`).
    var layoutCatchingUp: Bool { NewWorkspaceDefaultSlot.layoutCatchingUp(document(), rowsAt: liveShownAt) }

    /// Row content of listed workspaces changed (`SidebarRowFeed`): written in place, or shown again when it moves rows.
    func patch(_ changed: [SidebarWorkspace]) {
        livePlaces.patch(changed, in: &live) // its rows only, in place: no walk and copy of every section per row change
        #if DEBUG
        if fixture != nil { return }
        #endif
        // A moving chat's row says the move, not its live content: its patch shows the rows again, moves applied.
        if !chatMoves.isEmpty, changed.contains(where: { row in chatMoves.contains { $0.workspace == row.id } }) { return show() }
        if !model.patchWorkspaces(changed) { show() }
    }

    /// Folds or opens `group` at once and keeps that look until `body`
    /// replied and the home store holds it; a slow reply is sent again
    /// quietly, and only a refusal goes to `failed` (`SidebarRowEdits.saveFold`).
    func fold(_ group: GroupID, collapsed: Bool, on home: DaemonService, failed: @escaping @MainActor (ActionWorkFailure) -> Void,
              _ body: @escaping DaemonCommandBody) {
        let transaction = ClientTransactionID.generate()
        edits.saveFold(group, collapsed: collapsed, save: { await home.failure("update-personal-group", body) },
                       mayHaveApplied: { $0.mayHaveApplied }, refused: failed) { home.whenApplied(transaction, $0) }
    }

    /// Writes `group`'s fold into the live rows kept here (one group, no redraw).
    private func setLive(_ group: GroupID, collapsed: Bool) {
        guard let (s, n) = SidebarEdits.locateGroup(group, in: live), case var .group(shown) = live[s].nodes[n], shown.isCollapsed != collapsed else { return }
        shown.isCollapsed = collapsed; live[s].nodes[n] = .group(shown)
    }

    /// Applies an accepted document-backed group field edit in this turn so inline rename never flashes the previous value.
    func applyDocumentGroupEdit(_ intent: SidebarIntent) { if SidebarEdits.applyDocumentGroupEdit(intent, groupID: model.groupID(personal:), to: &live) { show() } }

    /// Sends `commands` for `edit`, each to its own daemon and each on its own (a slow or failed one never holds
    /// back the others, which were already told their workspaces close): the edit settles once every one replied and
    /// its daemon's store holds the result (read-your-writes), or at the first failure, which runs `failed` once.
    func send(_ edit: SidebarPendingEdits.Token?, _ commands: [(label: String, daemon: DaemonService, body: DaemonCommandBody)],
              failed onFailure: @escaping @MainActor (ActionWorkFailure) -> Void) {
        let (failed, applied) = edits.outcome(edit, failed: onFailure)
        guard !commands.isEmpty else {
            applied?()
            return
        }
        let replies = SidebarReplies(commands.count, failed: failed, applied: applied)
        for command in commands {
            // task-owner: one sidebar command; reports to the change's `Replies`
            Task {
                if let failure = await command.daemon.failure(command.label, command.body) { return replies.failed(failure) }
                // Its daemon's store holds it once that daemon's events up to the reply are applied.
                command.daemon.whenApplied(.generate(), replies.applied)
            }
        }
    }

    /// Sends one personal-state command to `home` for `edit`; `until`: sent again while unanswered, never undone.
    func send(_ label: String, edit: SidebarPendingEdits.Token?, on home: DaemonService, until claim: PersonalWriteLedger.Claim? = nil,
              failed: @escaping @MainActor (ActionWorkFailure) -> Void, _ body: @escaping DaemonCommandBody) {
        if let claim { home.sendUntilAnswered(label, until: claim, edits.outcome(edit, failed: failed), body) } else { send(edit, [(label, home, body)], failed: failed) }
    }
}

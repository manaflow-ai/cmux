public import CmuxNextCompat
import CmuxNextDesign
public import CmuxNextWakeups

/// A window's pending row edits and folds, held across live projections until their owner has them.
/// The app supplies redraw and confirmed-fold callbacks; this state has no daemon or window dependency.
@MainActor
public final class SidebarRowEdits {
    private let model: SidebarModel
    private let redraw: @MainActor () -> Void
    private let confirmedFold: @MainActor (GroupID, Bool) -> Void
    private var pending = SidebarPendingEdits()
    /// The pending folds, kept by the `sidebar_rules` op's `fold_*` rules (cmux-layout-reducer sidebar_rules.rs).
    private var folds = RustSidebarRules.Folds()
    private var foldFollow: Task<Void, Never>?
    /// The closes the press showed (`closeAtPress`): each one's pending edit and the workspaces it closes, until a
    /// rows pass runs with none of them closing any more (`settlePressedCloses`).
    public private(set) var pressedCloses: [(edit: SidebarPendingEdits.Token, ids: Set<String>)] = []

    /// Creates state for one sidebar, with callbacks that redraw its rows and update its live fold cache.
    public init(model: SidebarModel, redraw: @escaping @MainActor () -> Void,
                confirmedFold: @escaping @MainActor (GroupID, Bool) -> Void) {
        self.model = model
        self.redraw = redraw
        self.confirmedFold = confirmedFold
    }

    /// Applies pending edits to the owner's rows, before pending creates are inserted.
    public func applying(to live: [SidebarSection]) -> [SidebarSection] { pending.apply(to: live) }

    /// Holds pending folds over the composed rows. A document fold leaves once the live rows show it.
    public func applyFolds(to sections: inout [SidebarSection]) {
        guard !folds.folds.isEmpty else { return }
        var shown: [String: Bool] = [:]
        for group in folds.folds.keys {
            guard let (s, n) = SidebarEdits.locateGroup(GroupID(group), in: sections), case let .group(found) = sections[s].nodes[n] else { continue }
            shown[group] = found.isCollapsed
        }
        let writes = foldRule("fold_apply", edit: { $0.shown = shown })?.writes ?? []
        for case let .pair(write) in writes {
            guard let (s, n) = SidebarEdits.locateGroup(GroupID(write.group), in: sections), case var .group(found) = sections[s].nodes[n] else { continue }
            found.isCollapsed = write.collapsed
            sections[s].nodes[n] = .group(found)
        }
    }

    /// Shows a fold now and returns its settlement. A later click's fold is never settled by this one.
    public func fold(_ group: GroupID, collapsed: Bool) -> @MainActor () -> Void {
        let serial = addFold(group, collapsed: collapsed, untilShown: false)
        return { [weak self] in
            if let self, let serial { _ = foldRule("fold_settle", group) { $0.serial = serial } }
        }
    }

    /// Whether `group` still shows a pending fold to `collapsed`: a later click (or a settle) replaces it,
    /// and then a retried save of this one must not go out.
    public func holdsFold(_ group: GroupID, collapsed: Bool) -> Bool { foldRule("fold_holds", group) { $0.collapsed = collapsed }?.holds ?? false }

    /// Shows a fold now and saves it in the background: `save` returns nil once the daemon replied, and
    /// `saved` then gets the settlement. A failure that only missed its deadline (`mayHaveApplied`) is sent
    /// again with no notice (``SidebarFoldPersist``), unless a later click replaced the fold; a refusal
    /// drops the fold and goes to `refused`.
    public func saveFold<Failure: Sendable>(_ group: GroupID, collapsed: Bool, backoff: Backoff = SidebarFoldPersist.backoff,
                                            save: @escaping @MainActor () async -> Failure?,
                                            mayHaveApplied: @escaping @MainActor (Failure) -> Bool,
                                            refused: @escaping @MainActor (Failure) -> Void,
                                            saved: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void) {
        let settle = fold(group, collapsed: collapsed)
        // task-owner: one fold save and at most SidebarFoldPersist.retries re-sends; ends at a reply, a refusal,
        // the last retry, or a later click on the group
        Task { [weak self] in
            var backoff = backoff
            var attempt = 0
            while let failure = await save() {
                switch SidebarFoldPersist.after(attempt: attempt, mayHaveApplied: mayHaveApplied(failure)) {
                case .refused:
                    settle()
                    return refused(failure)
                case .giveUp:
                    return settle() // the daemon may still apply it; its echo shows what it holds
                case .retry:
                    // concurrency-allow: Backoff.wait is an async clock sleep (it suspends this task, never blocks the main thread)
                    do { try await backoff.wait(owner: "sidebar.foldSave") } catch { return settle() }
                    guard let self, holdsFold(group, collapsed: collapsed) else { return }
                    attempt += 1
                }
            }
            saved(settle)
        }
    }

    /// Shows a document fold until its echo reaches the live rows, or a refusal drops it.
    public func foldShown(_ group: GroupID, collapsed: Bool) { _ = addFold(group, collapsed: collapsed, untilShown: true) }

    /// Drops a refused document fold and redraws the owner's rows.
    public func dropFold(_ group: GroupID) {
        if foldRule("fold_drop", group)?.dropped == true { redraw() }
    }

    /// Follows fold-only document batches without rebuilding all rows.
    public func followFolds(of store: SidebarDocStore) {
        foldFollow?.cancel()
        // task-owner: this window's row edits; ends when they or the store go away, replaced by a second call
        foldFollow = Task { [weak self, weak store] in
            for await _ in ObservationStream({ store?.foldRevision }) {
                guard let self, let store else { return }
                // Earlier echoes cannot replace a newer click's look (`fold_echo`).
                let last = store.lastFolds.map { RustSidebarRules.GroupFold($0.key, $0.value) }
                let writes = foldRule("fold_echo", edit: { $0.last = last })?.writes ?? []
                for case let .echo(write) in writes {
                    if write.confirmed { confirmedFold(GroupID(write.group), write.collapsed) }
                    if write.set_model { model.setGroupCollapsed(GroupID(write.group), write.collapsed) }
                }
            }
        }
    }

    /// Records a pending fold (`fold_add`) and shows it in the model; its serial, nil when the op refused.
    private func addFold(_ group: GroupID, collapsed: Bool, untilShown: Bool) -> Int? {
        defer { model.setGroupCollapsed(group, collapsed) }
        return foldRule("fold_add", group) { request in
            request.collapsed = collapsed
            request.until_shown = untilShown
        }?.serial
    }

    /// Calls a `fold_*` rule over the pending folds and keeps the folds it answers.
    private func foldRule(_ rule: String, _ group: GroupID? = nil, edit: (inout RustSidebarRules.Request) -> Void = { _ in }) -> RustSidebarRules.Reply? {
        var request = RustSidebarRules.Request(rule)
        request.folds = folds
        request.group = group?.rawValue
        edit(&request)
        let reply = RustSidebarRules.call(request)
        if let next = reply?.folds { folds = next }
        return reply
    }

    /// Shows an intent until its commands settle.
    public func add(_ intent: SidebarIntent) -> SidebarPendingEdits.Token {
        let edit = pending.add(intent)
        redraw()
        return edit
    }

    /// Cmd-W's own turn (option 2a): `ids` leave the rows shown now as one pending `.close` edit over `live`, the rows
    /// the owner's last rows pass showed, the way a group's close leaves (`SidebarIntent.closeGroup`), instead of a rows
    /// pass that walks every workspace of the window in the press's turn. That pass runs on its own hop (what it reads
    /// changed) and confirms; the edit leaves at the first pass after the close ended (`settlePressedCloses`).
    ///
    /// False, and nothing shown, unless every one of `ids` is listed in `live` and only in a machine's list: a closed
    /// workspace stays in Pinned and custom sections (the document keeps it there), and a create's stand-in row is not
    /// in `live`; only the rows pass knows those, so the caller runs it.
    public func closeAtPress(_ ids: [String], over live: [SidebarSection]) -> Bool {
        let wanted = Set(ids.map(WorkspaceID.init))
        guard !wanted.isEmpty else { return false }
        var found: Set<WorkspaceID> = []
        for section in live {
            for node in section.nodes {
                let listed: [WorkspaceID] = switch node {
                case let .workspace(ws): wanted.contains(ws.id) ? [ws.id] : []
                case let .group(group): group.workspaces.map(\.id).filter(wanted.contains)
                case .item: []
                }
                guard !listed.isEmpty else { continue }
                guard case .machine = section.kind else { return false }
                found.formUnion(listed)
            }
        }
        guard found == wanted else { return false }
        pressedCloses.append((add(.close(ids.map(WorkspaceID.init))), Set(ids)))
        return true
    }

    /// Drops, with no redraw (the owner's show draws next), the press edits of closes no longer in `closing` (the
    /// store holds them, or they were refused and their rows list again); true when one left.
    public func settlePressedCloses(closing: Set<String>) -> Bool {
        guard !pressedCloses.isEmpty else { return false }
        let ended = pressedCloses.filter { $0.ids.isDisjoint(with: closing) }
        guard !ended.isEmpty else { return false }
        pressedCloses.removeAll { $0.ids.isDisjoint(with: closing) }
        for close in ended { pending.settle(close.edit) }
        return true
    }

    /// Releases an edit and redraws the owner's current state.
    public func settle(_ edit: SidebarPendingEdits.Token?) {
        guard let edit else { return }
        pending.settle(edit)
        redraw()
    }

    /// Settlement callbacks for a command: failure releases the edit before reporting; success waits for its owner.
    public func outcome<Failure>(_ edit: SidebarPendingEdits.Token?, failed onFailure: @escaping @MainActor (Failure) -> Void)
        -> (failed: @MainActor (Failure) -> Void, applied: (@MainActor () -> Void)?) {
        let failed: @MainActor (Failure) -> Void = { [weak self] failure in
            self?.settle(edit)
            onFailure(failure)
        }
        guard let edit else { return (failed, nil) }
        return (failed, { [weak self] in self?.settle(edit) })
    }
}

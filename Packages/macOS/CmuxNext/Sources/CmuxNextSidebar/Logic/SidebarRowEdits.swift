import CmuxNextCompat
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
    /// The pending folds; each change is decided by `sidebar_rules` (cmux-layout-reducer) `fold_*`.
    private var folds = Folds()
    private var foldFollow: Task<Void, Never>?

    /// The `sidebar_rules` fold state: each group's pending fold, and the last serial given.
    private struct Folds: Codable {
        struct Fold: Codable { var collapsed: Bool; var serial: Int; var until_shown: Bool }
        var folds: [String: Fold] = [:]
        var serial = 0
    }

    private struct FoldsReply: Decodable { let folds: Folds }

    /// Runs one fold rule over the pending folds, keeping the state it returns.
    private func foldRule<Reply: Decodable>(_ request: some Encodable, as: Reply.Type, folds next: (Reply) -> Folds) -> Reply? {
        guard let reply = RustSidebarClient.call("sidebar_rules", request, as: Reply.self) else { return nil }
        folds = next(reply)
        return reply
    }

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
        var places: [String: (Int, Int)] = [:], shown: [String: Bool] = [:]
        for id in folds.folds.keys {
            guard let (s, n) = SidebarEdits.locateGroup(GroupID(id), in: sections), case let .group(group) = sections[s].nodes[n] else { continue }
            places[id] = (s, n)
            shown[id] = group.isCollapsed
        }
        struct Request: Encodable { let rule = "fold_apply"; let folds: Folds; let shown: [String: Bool] }
        struct Reply: Decodable { let folds: Folds; let writes: [Write] }
        struct Write: Decodable {
            let group: String, collapsed: Bool
            init(from decoder: any Decoder) throws {
                var pair = try decoder.unkeyedContainer()
                (group, collapsed) = (try pair.decode(String.self), try pair.decode(Bool.self))
            }
        }
        guard let reply = foldRule(Request(folds: folds, shown: shown), as: Reply.self, folds: \.folds) else { return }
        for write in reply.writes {
            guard let (s, n) = places[write.group], case var .group(group) = sections[s].nodes[n] else { continue }
            group.isCollapsed = write.collapsed
            sections[s].nodes[n] = .group(group)
        }
    }

    /// Adds a pending fold (`fold_add`) and returns its serial.
    private func addFold(_ group: GroupID, collapsed: Bool, untilShown: Bool) -> Int {
        struct Request: Encodable { let rule = "fold_add"; let folds: Folds; let group: String; let collapsed: Bool; let until_shown: Bool }
        struct Reply: Decodable { let folds: Folds; let serial: Int }
        let request = Request(folds: folds, group: group.rawValue, collapsed: collapsed, until_shown: untilShown)
        return foldRule(request, as: Reply.self, folds: \.folds)?.serial ?? 0
    }

    /// Shows a fold now and returns its settlement. A later click's fold is never settled by this one.
    public func fold(_ group: GroupID, collapsed: Bool) -> @MainActor () -> Void {
        let serial = addFold(group, collapsed: collapsed, untilShown: false)
        model.setGroupCollapsed(group, collapsed)
        return { [weak self] in
            guard let self else { return }
            struct Request: Encodable { let rule = "fold_settle"; let folds: Folds; let group: String; let serial: Int }
            _ = foldRule(Request(folds: folds, group: group.rawValue, serial: serial), as: FoldsReply.self, folds: \.folds)
        }
    }

    /// Whether `group` still shows a pending fold to `collapsed`: a later click (or a settle) replaces it,
    /// and then a retried save of this one must not go out.
    public func holdsFold(_ group: GroupID, collapsed: Bool) -> Bool {
        struct Request: Encodable { let rule = "fold_holds"; let folds: Folds; let group: String; let collapsed: Bool }
        struct Reply: Decodable { let holds: Bool }
        let request = Request(folds: folds, group: group.rawValue, collapsed: collapsed)
        return RustSidebarClient.call("sidebar_rules", request, as: Reply.self)?.holds ?? false
    }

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
    public func foldShown(_ group: GroupID, collapsed: Bool) {
        _ = addFold(group, collapsed: collapsed, untilShown: true)
        model.setGroupCollapsed(group, collapsed)
    }

    /// Drops a refused document fold and redraws the owner's rows.
    public func dropFold(_ group: GroupID) {
        struct Request: Encodable { let rule = "fold_drop"; let folds: Folds; let group: String }
        struct Reply: Decodable { let folds: Folds; let dropped: Bool }
        guard foldRule(Request(folds: folds, group: group.rawValue), as: Reply.self, folds: \.folds)?.dropped == true else { return }
        redraw()
    }

    /// Follows fold-only document batches without rebuilding all rows.
    public func followFolds(of store: SidebarDocStore) {
        foldFollow?.cancel()
        // task-owner: this window's row edits; ends when they or the store go away, replaced by a second call
        foldFollow = Task { [weak self, weak store] in
            for await _ in ObservationStream({ store?.foldRevision }) {
                guard let self, let store else { return }
                // Earlier echoes cannot replace a newer click's look (`fold_echo`).
                for write in followed(store.lastFolds.map { ($0.0, $0.1) }) {
                    let group = GroupID(write.group)
                    if write.confirmed { confirmedFold(group, write.collapsed) }
                    if write.set_model { model.setGroupCollapsed(group, write.collapsed) }
                }
            }
        }
    }

    private struct EchoWrite: Decodable { let group: String; let collapsed: Bool; let set_model: Bool; let confirmed: Bool }

    /// What one fold-only document batch writes, by `fold_echo`.
    private func followed(_ last: [(String, Bool)]) -> [EchoWrite] {
        guard !last.isEmpty else { return [] }
        struct Pair: Encodable {
            let group: String, collapsed: Bool
            func encode(to encoder: any Encoder) throws {
                var pair = encoder.unkeyedContainer()
                try pair.encode(group)
                try pair.encode(collapsed)
            }
        }
        struct Request: Encodable { let rule = "fold_echo"; let folds: Folds; let last: [Pair] }
        struct Reply: Decodable { let folds: Folds; let writes: [EchoWrite] }
        let request = Request(folds: folds, last: last.map { Pair(group: $0.0, collapsed: $0.1) })
        return foldRule(request, as: Reply.self, folds: \.folds)?.writes ?? []
    }

    /// Shows an intent until its commands settle.
    public func add(_ intent: SidebarIntent) -> SidebarPendingEdits.Token {
        let edit = pending.add(intent)
        redraw()
        return edit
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

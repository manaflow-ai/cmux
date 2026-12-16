import CmuxNextCompat
public import CmuxNextDaemon
import Foundation
public import Observation
import os

/// The one owner of what happens to a workspace with no pane.
///
/// A workspace whose last tab closed (Cmd-W, the tab's x, the CLI, or the
/// process exiting) closes: this connection saw it with a pane, then without
/// one (dogfood nxdog9, REWRITE.md round 3). The window rule then closes a
/// window that held only that workspace (`WindowRegistry`).
///
/// A workspace that has never held a pane stays empty so the app can show its
/// new-workspace actions. A workspace that was populated and loses its last
/// terminal is repaired after checking the terminal registry. What was seen
/// counts across connection epochs so a daemon restart still recovers a host
/// that died, while a genuinely new empty workspace remains available for
/// the empty-state UI.
///
/// Two paths create a workspace's first terminal: this app populating a
/// workspace it just created (create-workspace, then create-terminal), and
/// the repair. Both answer before their pane delta reaches the mirror, and
/// meanwhile the workspace still looks empty. Each workspace therefore has a
/// `FirstTerminal` state here from the moment either path starts until the
/// store reports the workspace populated, and a workspace with a state is
/// never repaired or closed. A failed request releases it; the next store
/// change retries.
///
/// Process-wide per daemon, so two windows showing the same workspace send
/// one command, and a workspace no window shows closes too.
///
/// Observable through `states` (`isSettling`): a window shows nothing,
/// rather than the new-workspace actions, while its workspace is settling.
/// A failed first terminal is kept in `failures` and shown with a retry,
/// not refilled by itself on that connection (cx-tzlqb).
@MainActor @Observable
public final class EmptyWorkspaceRepair {
    /// Who is giving a workspace its first terminal.
    public enum FirstTerminal: Equatable {
        /// This app is running create-workspace + create-terminal
        /// (`populating`); the count of nested callers.
        case populating(Int)
        /// A create-terminal was sent (a repair) or answered (either path);
        /// waiting for the store to show a pane.
        case awaitingPane
        /// This app is moving every tab out of the workspace and closes it
        /// afterwards (a tab drag), or its last tab closed and it is being
        /// closed: it is empty on purpose, never repaired.
        case closing
    }

    /// Creates the first terminal of `key` (`create-terminal`, which adds the
    /// first screen and pane). Returns the new surface. Tests replace it.
    @ObservationIgnored public var create: @MainActor (WorkspaceKey) async throws -> SurfaceID?
    /// Closes `key`, a workspace whose last tab closed. Tests replace it.
    @ObservationIgnored public var close: @MainActor (WorkspaceKey) async throws -> Void = { _ in }
    /// Why `key` lost its last pane. Tests replace it.
    @ObservationIgnored public var cause: @MainActor (WorkspaceKey) async -> EmptiedWorkspaceCause
    /// Whether commands can run now. Tests replace it.
    @ObservationIgnored public var canCreate: @MainActor () -> Bool
    /// Whether `key` stays empty on purpose: a dock, on its empty Dock page (Austin 2026-12-10); the App sets it.
    @ObservationIgnored public var keepsEmpty: @MainActor (WorkspaceKey) -> Bool = { _ in false }
    public private(set) var states: [WorkspaceKey: FirstTerminal] = [:]
    /// Why a workspace's first terminal failed, until a pane shows or New.
    private(set) var failures: [WorkspaceKey: String] = [:]
    /// Each failure's connection epoch: a reconnect lifts the refill hold.
    @ObservationIgnored private var failureEpochs: [WorkspaceKey: Int] = [:]
    /// Created workspaces whose terminal and then close failed: released.
    @ObservationIgnored private var keptAfterFailedClose: Set<WorkspaceKey> = []
    /// The last emptied workspaces and what this app did with each (closed,
    /// or kept with a new terminal), newest last, for `debug.windows`: a
    /// workspace that disappears is always explained.
    @ObservationIgnored public private(set) var decisions: [(key: WorkspaceKey, cause: EmptiedWorkspaceCause)] = []
    /// Workspaces seen with a pane, with the connection epoch they were seen
    /// on: one seen on the current connection that has no pane now had its
    /// last tab closed.
    @ObservationIgnored private var populated: [WorkspaceKey: Int] = [:]
    /// Workspaces that have ever held a pane in this daemon session. This is
    /// separate from `populated`: the latter identifies a last-tab close on
    /// the current connection, while this set lets a reconnect distinguish a
    /// lost terminal from a workspace created empty for the new-tab flow.
    @ObservationIgnored private var everPopulated: Set<WorkspaceKey> = []
    /// The daemon store's connection epoch. Tests replace it.
    /// Explicit New may create the chat page; crash recovery still creates a terminal.
    @ObservationIgnored var createConversation: @MainActor (NewConversationTabRequest) async throws -> SurfaceID
    @ObservationIgnored public var createFirst: (@MainActor (WorkspaceKey) async throws -> SurfaceID?)?

    @ObservationIgnored public var epoch: @MainActor () -> Int
    /// Whether the store holds a live snapshot. The launch snapshot's
    /// provisional tree was not seen on any connection, so a workspace it
    /// shows with a pane must not count as emptied when the live tree shows
    /// it without one (the daemon restarted without its terminals): that one
    /// is repaired. Tests replace it.
    @ObservationIgnored public var isLive: @MainActor () -> Bool
    @ObservationIgnored private var observation: Task<Void, Never>?
    /// The store observed; weak, the store owns its life.
    @ObservationIgnored private weak var store: DaemonStore?
    /// One pane observation per workspace in the store (`watch`).
    @ObservationIgnored private var watchers: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// The live tree epoch whose workspaces were all examined.
    @ObservationIgnored private var checkedTreeEpoch: Int??
    /// Whether each watched workspace had a pane when last examined.
    @ObservationIgnored private var seenPane: [ObjectIdentifier: Bool] = [:]
    /// Emptied workspaces to examine again on the next change (`retryPending`).
    @ObservationIgnored private var retries: Set<WorkspaceKey> = []
    /// Workspaces examined for a missing pane since launch: a store change
    /// that touches none of them must examine none (sidebar churn).
    @ObservationIgnored private(set) var visited = 0
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.empty-workspace")
    private let createLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.workspace-create")

    /// The daemon-facing closures come from the App (`init(daemon:)`), which
    /// owns the connection and the workspace close path.
    public init(store: DaemonStore,
                create: @escaping @MainActor (WorkspaceKey) async throws -> SurfaceID?,
                close: @escaping @MainActor (WorkspaceKey) async throws -> Void,
                cause: @escaping @MainActor (WorkspaceKey) async -> EmptiedWorkspaceCause,
                canCreate: @escaping @MainActor () -> Bool,
                epoch: @escaping @MainActor () -> Int,
                isLive: @escaping @MainActor () -> Bool,
                connection: @escaping @MainActor () -> DaemonConnection? = { nil }) {
        createConversation = { request in
            guard let connection = connection() else { throw DaemonError.notConnected }
            return try await connection.newFirstTab(request, until: .now.advanced(by: .seconds(30))).surface
        }
        self.create = create
        self.close = close
        self.cause = cause
        self.canCreate = canCreate
        self.epoch = epoch
        self.isLive = isLive
        observe(store)
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            observation?.cancel()
            for task in watchers.values { task.cancel() }
        }
    }

    /// One observation per workspace of whether it has a pane, which wakes
    /// only when that workspace gains its first pane or loses its last, plus
    /// one store observation of membership and of the connection's first live
    /// tree. A move, a group change or a change to another workspace wakes
    /// nothing here (sidebar churn: this looked at every workspace on each).
    private func observe(_ store: DaemonStore) {
        self.store = store
        observation = Task { [weak self, weak store] in
            for await _ in ObservationStream({ () -> [String] in
                guard let store else { return [] }
                // Turning live counts as a change: a tree drawn from the
                // launch snapshot is first seen on a connection then.
                return [String(store.isLoaded), String(store.isProvisional), String(store.workspaceSetRevision),
                        store.liveTreeEpoch.map(String.init) ?? "-"]
            }) {
                guard let self, let store else { return }
                self.membershipDidChange(store)
            }
        }
    }

    /// Watches the workspaces that joined, stops watching the ones that left,
    /// and forgets what it held for those. On a connection's first live tree
    /// it examines every workspace once: what was seen with a pane on the old
    /// connection counts again only if the new one shows it with a pane.
    /// O(workspaces) only on a membership change or a new connection.
    private func membershipDidChange(_ store: DaemonStore) {
        let current = store.workspaces
        let everyOne = isLive() && checkedTreeEpoch != store.liveTreeEpoch
        if everyOne { checkedTreeEpoch = store.liveTreeEpoch }
        var live = Set<ObjectIdentifier>()
        live.reserveCapacity(current.count)
        for workspace in current {
            let id = ObjectIdentifier(workspace)
            live.insert(id)
            let joined = watchers[id] == nil
            if joined { watchers[id] = watch(workspace) }
            if joined || everyOne { workspaceDidChange(workspace) }
        }
        for (id, task) in watchers where !live.contains(id) {
            task.cancel()
            watchers[id] = nil
            seenPane[id] = nil
        }
        let present = Set(current.compactMap(\.key))
        populated = populated.filter { present.contains($0.key) }
        for key in states.keys where !present.contains(key) && states[key] == .closing { states[key] = nil }
        for key in failures.keys where !present.contains(key) { clearFailure(key) }
        keptAfterFailedClose.formIntersection(present)
        retries.formIntersection(present)
        retryPending()
    }

    /// Follows whether `workspace` has a pane; wakes only when that flips.
    private func watch(_ workspace: WorkspaceModel) -> Task<Void, Never> {
        // task-owner: one per watched workspace in `watchers`, cancelled when it leaves the store or the repair goes
        Task { [weak self, weak workspace] in
            for await hasPane in ObservationStream({ workspace.map(Self.hasPane) ?? false }) {
                guard let self, let workspace else { return }
                // The membership pass examined it when it joined; only a flip since counts.
                guard self.seenPane[ObjectIdentifier(workspace)] != hasPane else { continue }
                self.workspaceDidChange(workspace)
                self.retryPending()
            }
        }
    }

    /// `workspace` gained its first pane or lost its last.
    private func workspaceDidChange(_ workspace: WorkspaceModel) {
        visited += 1
        let hasPane = Self.hasPane(workspace)
        seenPane[ObjectIdentifier(workspace)] = hasPane
        guard let key = workspace.key else { return }
        // The launch snapshot can contain a pane before the live tree arrives.
        // Remember that evidence, but do not close or repair anything until
        // the daemon has supplied a live snapshot.
        if hasPane { everPopulated.insert(key) }
        guard isLive(), !Self.isHome(workspace) else { return }
        if hasPane {
            notePopulated(key)
        } else {
            closeIfEmptied(key)
        }
    }

    /// Emptied workspaces whose close could not start (no connection to
    /// send it on): examined again on the next change this repair sees
    /// (O(retries), never every workspace).
    private func retryPending() {
        guard !retries.isEmpty, let store else { return }
        let pending = retries
        retries.removeAll()
        for key in pending {
            guard let workspace = store.workspace(id: key.rawValue), workspace.key == key else { continue }
            workspaceDidChange(workspace)
        }
    }

    /// The store's home workspace (workspace-kind-v1) starts empty on
    /// purpose and the daemon never closes it: HomeService owns its content
    /// (the Chief conversation tab), so it is neither repaired nor closed; nor is a window's own
    /// Home (cmux#27880), whose page the app makes.
    private static func isHome(_ workspace: WorkspaceModel) -> Bool {
        workspace.isAnyHome
    }

    private static func hasPane(_ workspace: WorkspaceModel) -> Bool {
        !workspace.screens.allSatisfy(\.panes.isEmpty)
    }

    private func notePopulated(_ key: WorkspaceKey) {
        populated[key] = epoch()
        if failures[key] != nil { clearFailure(key) }
        // Whoever created the terminal is done, unless this app is still
        // inside its own populate call or closing it.
        if states[key] == .awaitingPane { states[key] = nil }
    }

    /// Closes `key` when this connection saw it with a pane and nothing
    /// else owns it. Returns whether `key` is (being) closed.
    @discardableResult
    private func closeIfEmptied(_ key: WorkspaceKey) -> Bool {
        if keepsEmpty(key) { populated[key] = nil; return true } // a dock kept empty: neither closed nor filled, no tab opened
        guard populated[key] == epoch(), states[key] == nil else { return states[key] == .closing }
        // Disconnected: the next change this repair sees tries again.
        guard canCreate() else { retries.insert(key); return false }
        states[key] = .closing
        let populatedEpoch = populated.removeValue(forKey: key)
        let close = close, cause = cause, create = create
        // task-owner: one decision per emptied workspace; the claim is the state above
        Task {
            // A lost terminal (its host died: crash, kill, reboot) is not a
            // closed tab: the workspace stays and gets a new terminal.
            if await cause(key) == .terminalLost {
                guard states[key] == .closing else { return }
                states[key] = .awaitingPane
                record(key, .terminalLost)
                logger.info("workspace \(key.rawValue, privacy: .public) lost its last terminal; keeping it with a new terminal")
                do {
                    _ = try await create(key)
                } catch {
                    if states[key] == .awaitingPane { states[key] = nil; recordFailure(key, error) }
                    logger.error("refilling a workspace with a lost terminal failed: \(String(describing: error), privacy: .public)")
                }
                return
            }
            record(key, .tabClosed)
            logger.info("workspace \(key.rawValue, privacy: .public) lost its last tab; closing it")
            do {
                try await close(key)
            } catch {
                // Still open: keep the last-tab-close evidence, so the next
                // change this repair sees closes it again instead of refilling
                // it with a terminal (#17632). Only when nothing newer replaced
                // it: after a reconnect (a new epoch) the old evidence is stale,
                // and a pane seen on the new connection already recorded its own.
                // Either way the workspace is examined again on the next change:
                // its pane changes were ignored while the close owned it, so it
                // may be empty again with that newer evidence.
                if states[key] == .closing {
                    states[key] = nil
                    if let populatedEpoch, populatedEpoch == epoch(), populated[key] == nil {
                        populated[key] = populatedEpoch
                    }
                    // A reconnect can replace the workspace model while this close is in
                    // flight, so its pane flip may not reach the old watcher. The failed close
                    // still proves that this workspace had a terminal before it emptied; carry
                    // that evidence into the current epoch for the retry.
                    if populated[key] != epoch() { populated[key] = epoch() }
                    // Pane changes observed while the close was owned by this task were
                    // intentionally ignored. Re-examine the workspace on the next store change
                    // even when a reconnect replaced its evidence; a populated workspace is a
                    // no-op, while an empty one gets the close it missed.
                    retries.insert(key)
                }
                logger.error("closing emptied workspace failed: \(String(describing: error), privacy: .public)")
            }
        }
        return true
    }

    private func record(_ key: WorkspaceKey, _ cause: EmptiedWorkspaceCause) {
        decisions.append((key, cause))
        if decisions.count > 32 { decisions.removeFirst(decisions.count - 32) }
    }

    /// Checks `workspace` after a store change. A populated workspace whose last tab closed is closed; a previously
    /// populated one whose host died is refilled. A new empty one gets its first tab (`createFirst`) when `opensFirstTab`
    /// (its window shows it on this Mac), else `WorkspaceContentController` shows its empty page; never after a failure.
    public func check(_ workspace: WorkspaceModel, opensFirstTab: Bool = false, created: @escaping @MainActor (SurfaceID) -> Void) {
        guard let key = workspace.key, isLive(), !Self.isHome(workspace) else { return }
        guard !Self.hasPane(workspace) else { return notePopulated(key) }
        if let failed = failureEpochs[key], failed != epoch(), everPopulated.contains(key) { clearFailure(key) }
        guard states[key] == nil, !closeIfEmptied(key), failures[key] == nil, everPopulated.contains(key) || opensFirstTab else { return }
        createTab(key, create: everPopulated.contains(key) ? create : createFirst ?? create, created: created)
    }

    /// Creates the first tab after an explicit New action.
    /// The state claim makes repeated key presses idempotent while the daemon
    /// delta is still in flight.
    public func createFirstTab(_ key: WorkspaceKey, terminal: Bool = false, conversation: String? = nil, created: @escaping @MainActor (SurfaceID) -> Void = { _ in }) {
        guard states[key] == nil, canCreate() else { return }
        clearFailure(key)
        if let conversation {
            guard let workspace = store?.workspace(key: key) else { return }
            let request = NewConversationTabRequest(conversation: conversation, workspace: workspace.handle,
                                                    origin: "cmux-next-dock", mutationID: UUID().uuidString)
            createTab(key, create: { [createConversation] _ in try await createConversation(request) }, created: created)
        } else {
            createTab(key, create: terminal ? create : createFirst ?? create, created: created)
        }
    }

    private func createTab(_ key: WorkspaceKey, create: @escaping @MainActor (WorkspaceKey) async throws -> SurfaceID?,
                           created: @escaping @MainActor (SurfaceID) -> Void) {
        guard states[key] == nil, canCreate() else { return }
        states[key] = .awaitingPane
        logger.info("workspace \(key.rawValue, privacy: .public) requested a new tab")
        Task {
            do {
                if let surface = try await create(key) { created(surface) }
            } catch {
                if states[key] == .awaitingPane { states[key] = nil; recordFailure(key, error) }
                logger.error("creating a terminal for an empty workspace failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// `key` is emptied on purpose (its tabs are moving to another
    /// workspace) and will close: no repair until `endClosing`.
    public func beginClosing(_ key: WorkspaceKey) { states[key] = .closing }

    /// The move failed (the tabs stayed): repairs apply again.
    public func endClosing(_ key: WorkspaceKey) {
        if states[key] == .closing { states[key] = nil }
    }

    /// A person's first tab in an existing empty workspace (Cmd-T): a failure
    /// releases it with its reason; `populating` would leave it `.closing`
    /// (blank, every later Cmd-T dropped, cx-tzlqb).
    public func fillFirstTab<T>(_ key: WorkspaceKey, _ body: () async throws -> T) async throws -> T {
        states[key] = .awaitingPane
        clearFailure(key)
        do {
            return try await body()
        } catch {
            if states[key] == .awaitingPane { states[key] = nil; recordFailure(key, error) }
            throw error
        }
    }

    /// Creates workspace `key` (`createWorkspace`) and its first terminal or tab (`createTerminal`),
    /// and never leaves it half-created: when a step fails, `closeWorkspace` closes the key unless
    /// Rust's `workspace_creation_failure_plan` says not to (a refused create made nothing, and the
    /// key may name a live workspace). The step's failure stays the one error thrown; a failed close
    /// is logged and, as `workspace_creation_failure_end` answers, keeps the key for the repair.
    public func withTerminal<T>(
        _ key: WorkspaceKey,
        createWorkspace: () async throws -> Void,
        createTerminal: (WorkspaceKey) async throws -> T,
        closeWorkspace: (WorkspaceKey) async throws -> Void
    ) async throws -> T {
        var step = FailedStep.createWorkspace
        do {
            try await createWorkspace()
            step = .firstTab
            return try await createTerminal(key)
        } catch {
            let plan = Self.failurePlan(step, error)
            var closeFailed = false
            if plan.closes { do {
                try await closeWorkspace(key)
            } catch let closeError {
                closeFailed = true
                createLogger.error("closing a half-created workspace failed: \(String(describing: closeError), privacy: .public)")
            } }
            if Self.keepsAfterFailedClose(plan, closeFailed: closeFailed) { keptAfterFailedClose.insert(key) }
            throw error
        }
    }

    /// Marks `key` as being populated by this app for the duration of
    /// `body` (create-workspace then create-terminal). On success the
    /// workspace stays owned until the store shows its pane, because
    /// `body` returns with the create-terminal reply, before the delta. On
    /// failure the workspace is never repaired (its creator closes it).
    public func populating<T>(_ key: WorkspaceKey, _ body: () async throws -> T) async rethrows -> T {
        states[key] = Self.populate(states[key], finish: nil)?.state ?? .populating(1)
        do {
            let value = try await body()
            finishPopulating(key, succeeded: true)
            return value
        } catch {
            finishPopulating(key, succeeded: false, error: error)
            throw error
        }
    }

    /// Creates workspace `key` with the browser tab `tab` as its only tab, in one request
    /// (`workspace-first-tab-v1`), owned by this repair while it runs, so the repair never fills it.
    /// Nothing is half-created: the daemon takes the workspace back when it cannot make the tab.
    ///
    /// - Returns: The daemon's reply; its `firstTab` is the tab it made.
    public func createBrowserWorkspace(_ key: WorkspaceKey, name: String?, tab: WorkspaceFirstBrowserTab,
                                       on connection: DaemonConnection) async throws -> WorkspaceMutationResult {
        try await populating(key) {
            try await connection.createWorkspaceWithFirstTabWaitingForReply(name: name, key: key, firstTab: tab)
        }
    }

    private func recordFailure(_ key: WorkspaceKey, _ error: Error) {
        failures[key] = String(describing: error)
        failureEpochs[key] = epoch()
    }

    private func clearFailure(_ key: WorkspaceKey) {
        failures[key] = nil
        failureEpochs[key] = nil
    }

    /// One populate of `key` ends, as Rust's `workspace_creation_populating` answers: another
    /// populate keeps going; a failed one whose close failed clears the state and records the
    /// failure (the repair may fill it); else a success awaits its pane and a failure is closing
    /// (its creator closed it again: empty on purpose, never repaired; the state goes with it).
    private func finishPopulating(_ key: WorkspaceKey, succeeded: Bool, error: Error? = nil) {
        guard case .populating = states[key] else { return }
        let kept = keptAfterFailedClose.contains(key)
        guard let end = Self.populate(states[key], finish: (succeeded, kept)) else {
            states[key] = succeeded ? .awaitingPane : .closing // no answer: the plain end
            return
        }
        if end.clearsKept { keptAfterFailedClose.remove(key) }
        states[key] = end.state
        if end.recordsFailure, let error { recordFailure(key, error) }
    }
}

/// The half-created rules, asked of Rust (cmux-tui/crates/cmux-app-workspace-creation,
/// `half_created.rs`, ops `workspace_creation_failure_plan`, `_failure_end`, `_populating`).
extension EmptyWorkspaceRepair {
    /// The step of a create that failed.
    nonisolated enum FailedStep: String, Codable { case createWorkspace, firstTab }

    /// What a failed step does: `closes` closes the key.
    nonisolated struct FailurePlan: Codable { var refused: Bool; var closes: Bool }

    /// One populate's end: the key's next state, whether it leaves the kept set and whether the
    /// failure is recorded.
    struct PopulateEnd { var state: FirstTerminal?; var clearsKept: Bool; var recordsFailure: Bool }

    private nonisolated struct RepairState: Codable {
        var kind: String
        var count: Int?

        init(_ state: FirstTerminal?) {
            switch state {
            case nil: kind = "none"
            case .populating(let count)?: kind = "populating"; self.count = count
            case .awaitingPane?: kind = "awaitingPane"
            case .closing?: kind = "closing"
            }
        }

        /// The state (`.some(nil)`: none); nil for a state the create does not move (none come back).
        var firstTerminal: FirstTerminal?? {
            switch kind {
            case "none": .some(nil)
            case "populating": count.map { Optional(FirstTerminal.populating($0)) }
            case "awaitingPane": .some(.awaitingPane)
            case "closing": .some(.closing)
            default: nil
            }
        }
    }

    private nonisolated struct PlanRequest: Encodable { var step: FailedStep; var kind: String }
    private nonisolated struct EndRequest: Encodable { var plan: FailurePlan; var closeFailed: Bool }
    private nonisolated struct EndReply: Decodable { var keptAfterFailedClose: Bool }
    private nonisolated struct PopulateFinish: Encodable { var succeeded: Bool; var kept: Bool }
    private nonisolated struct PopulateRequest: Encodable { var state: RepairState; var finish: PopulateFinish? }
    private nonisolated struct PopulateReply: Decodable { var state: RepairState; var clearsKept: Bool; var recordsFailure: Bool }

    /// A failed `step` that threw `error`; no answer: close, unless a refused create.
    static func failurePlan(_ step: FailedStep, _ error: Error) -> FailurePlan {
        let command = (error as? DaemonError).map { if case .command = $0 { true } else { false } } ?? false
        return WorkspaceCreationFFI.call("failure_plan", PlanRequest(step: step, kind: command ? "command" : "other"), as: FailurePlan.self)
            ?? FailurePlan(refused: false, closes: true)
    }

    /// Whether a failed create whose close failed (`closeFailed`) keeps its key for the repair.
    static func keepsAfterFailedClose(_ plan: FailurePlan, closeFailed: Bool) -> Bool {
        WorkspaceCreationFFI.call("failure_end", EndRequest(plan: plan, closeFailed: closeFailed), as: EndReply.self)?
            .keptAfterFailedClose ?? closeFailed
    }

    /// A populate of `state` beginning (`finish` nil) or ending; nil when the library does not answer.
    static func populate(_ state: FirstTerminal?, finish: (succeeded: Bool, kept: Bool)?) -> PopulateEnd? {
        let request = PopulateRequest(state: RepairState(state), finish: finish.map { PopulateFinish(succeeded: $0.succeeded, kept: $0.kept) })
        guard let reply = WorkspaceCreationFFI.call("populating", request, as: PopulateReply.self),
              let next = reply.state.firstTerminal else { return nil }
        return PopulateEnd(state: next, clearsKept: reply.clearsKept, recordsFailure: reply.recordsFailure)
    }
}

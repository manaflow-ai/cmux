import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import Observation

/// Read once by a pass that asks ``SidebarRowIdentities``; moves when a model's names changed after a pass read them.
@Observable
fileprivate final class SidebarIdentityChanges {
    var epoch: UInt64 = 0
}

/// The stable names of the sidebar's workspaces, each read under an observation of its own.
///
/// The window's rows pass asks every workspace of the session for two names on every run: its key (which space shows
/// it) and its resource id (how the sidebar document names it). Read from the model inside the pass, each is one
/// observation access per workspace per pass: a registration the pass installs when it ends and one the next change
/// it hears cancels, all on the main thread, for two values that change about once in a workspace's life. At 1,500
/// workspaces the pass's tracking held one registration per workspace, and the next write the pass heard (the
/// document's projection, on every notified chat) cancelled every one of them inside that write.
///
/// Here each model's names are read once and kept as a plain value. A pass reads one counter under its tracking
/// (``observed()``) and then asks ``identity(of:)``, which reads nothing observable for a model whose observation is
/// armed. A model that is not observed yet (seen first, or changed since) is read from the model in the asking pass,
/// so that pass observes it as before, and is observed apart from the next turn on (`schedule`, a bounded number a
/// turn). A change that observation hears is read again on the next turn; the counter moves only when the names are
/// not the ones every pass was handed, so a write of the same names wakes no pass.
///
/// One per app: every window's pass asks the same models. Models are held weakly; a closed workspace's entry goes
/// when the table has doubled since it was swept.
@MainActor
public final class SidebarRowIdentities {
    /// A workspace's names: `key`, its stable key; `resource`, its resource id. Nil: the model has none (yet).
    nonisolated public struct Identity: Equatable, Sendable {
        public var key: String?
        public var resource: String?

        public init(key: String? = nil, resource: String? = nil) {
            self.key = key
            self.resource = resource
        }
    }

    /// Runs the observing of the models read since, later and outside every tracking.
    public typealias Schedule = (@escaping @MainActor @Sendable () -> Void) -> Void

    private final class Cell {
        weak var model: AnyObject?
        var value: Identity
        /// The model's observation is armed: `value` is the model's, and nothing reads the model to answer.
        var observed = false
        /// Waiting for `observe` to arm it.
        var queued = false
        /// Since its observation was last armed, passes were handed names that differ from each other: one of them
        /// may hold names its own tracking does not observe (it ran untracked, or in another window).
        var mixed = false
        /// The armed observation's generation; a callback of an older one is stale.
        var generation: UInt64 = 0
        let tracking = SingleArmedTracking()

        init(model: AnyObject, value: Identity) {
            self.model = model
            self.value = value
        }
    }

    /// Whether the rows pass works by change: the app's document keeps a table, and a window's pass keeps its
    /// sections and, in a section that changed, the rows that stand. On unless the app's environment says
    /// `CMUX_NEXT_SIDEBAR_PASS_BY_CHANGE=0` (read once): the pass then names every row at every run, as it did.
    /// The list's reload by delta has a switch of its own (`SidebarReloadDelta`), which this does not read.
    public nonisolated static let asked = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_PASS_BY_CHANGE"] != "0"

    private var cells: [ObjectIdentifier: Cell] = [:]
    private var unobserved: [ObjectIdentifier] = []
    private var observeScheduled = false
    /// The table's size at which the entries of models that are gone are dropped.
    private var sweepAt = 64
    /// Observations armed in one turn: a session's first pass queues every workspace, and one turn must not arm them all.
    static let perTurn = 512
    private let changes = SidebarIdentityChanges()
    private let read: @MainActor (AnyObject) -> Identity
    private let schedule: Schedule

    /// `read`: the names of one model now, read from the model. `schedule` defaults to the main queue's next turn.
    public init(read: @escaping @MainActor (AnyObject) -> Identity, schedule: Schedule? = nil) {
        self.read = read
        self.schedule = schedule ?? { work in MainDelivery().later(work) }
    }

    /// This table for a pass: call once inside the pass's tracking, so the pass runs again when a model's names
    /// changed, then ask ``identity(of:)`` for each model.
    public func observed() -> SidebarRowIdentities {
        _ = changes.epoch
        return self
    }

    /// The names of `model`. Reads the model only while its own observation is not armed (a model seen first, or
    /// one whose names may have changed): the caller's tracking then observes it, as a read of the model does.
    public func identity(of model: AnyObject) -> Identity {
        let id = ObjectIdentifier(model)
        if let cell = cells[id], cell.model === model {
            if cell.observed { return cell.value }
            let fresh = read(model)
            if fresh != cell.value { (cell.value, cell.mixed) = (fresh, true) }
            queue(id, cell)
            return fresh
        }
        // A model seen first, or a new one at the address of one that is gone.
        let cell = Cell(model: model, value: read(model))
        cells[id] = cell
        queue(id, cell)
        if cells.count >= sweepAt { sweep() }
        return cell.value
    }

    /// The models whose own observation is armed (tests).
    var observedCount: Int { cells.values.count(where: \.observed) }

    private func queue(_ id: ObjectIdentifier, _ cell: Cell) {
        guard !cell.queued else { return }
        cell.queued = true
        unobserved.append(id)
        guard !observeScheduled else { return }
        observeScheduled = true
        schedule { [weak self] in self?.observe() }
    }

    /// Arms the observation of the models read since (``perTurn`` of them, the rest on the next turn), outside every
    /// tracking, and wakes the passes once when a model's names are not the ones every pass was handed.
    private func observe() {
        observeScheduled = false
        let ids = unobserved.prefix(Self.perTurn)
        unobserved.removeFirst(ids.count)
        var changed = false
        for id in ids {
            guard let cell = cells[id] else { continue }
            cell.queued = false
            guard let model = cell.model else {
                cells.removeValue(forKey: id)
                continue
            }
            cell.generation &+= 1
            let generation = cell.generation
            let value = cell.tracking.track(shape: []) {
                read(model)
            } onChange: { [weak self] in
                MainDelivery().run { self?.heard(id, generation: generation) }
            }
            cell.observed = true
            if value != cell.value || cell.mixed { changed = true }
            (cell.value, cell.mixed) = (value, false)
        }
        if changed { changes.epoch &+= 1 }
        guard !unobserved.isEmpty else { return }
        observeScheduled = true
        schedule { [weak self] in self?.observe() }
    }

    /// A model's names are about to change (inside the write): its entry is read again on the next turn.
    private func heard(_ id: ObjectIdentifier, generation: UInt64) {
        guard let cell = cells[id], cell.generation == generation, cell.observed else { return }
        cell.observed = false
        queue(id, cell)
    }

    private func sweep() {
        cells = cells.filter { $0.value.model != nil }
        sweepAt = max(64, cells.count * 2)
    }
}

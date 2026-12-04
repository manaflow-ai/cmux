@_implementationOnly import CCmuxLayoutReducerFFI
public import CmuxNextDaemon

/// The contract every tab drag must honor: it ends exactly once, and the
/// source strip's detached tab comes back (`restore`) whenever the tab did
/// not move: cancel, no target, or a rejected commit. A committed drag
/// carries a client transaction id that settles it (daemon response or
/// transaction echo); a late or duplicate settle is ignored.
///
/// Every end also runs `release` exactly once: the drag's presentation (the
/// strip hiding the dragged tab) ends whatever the outcome, so the strip
/// shows the model's tabs again. A landed move into the tab's own strip
/// keeps the tab there; the strip must not wait for it to leave (the
/// dogfood "tab dropped on its own pane disappears" bug). Settle a landed
/// move only once the store holds its result (`DaemonStore.whenApplied`).
/// The phase rules are Rust (cmux-layout-reducer `tab_drag_ghost::lifecycle_step`);
/// the effects and the transaction id stay here.
@MainActor
public final class TabDragLifecycle {
    public enum Phase: Equatable, Sendable {
        case dragging
        case committing(ClientTransactionID)
        /// The move landed and the store holds its result.
        case settled
        /// The tab was restored to its origin.
        case restored
    }

    public private(set) var phase: Phase = .dragging
    private let restore: () -> Void
    private let release: () -> Void
    private let makeTransaction: () -> ClientTransactionID

    public init(makeTransaction: @escaping () -> ClientTransactionID = { .generate() }, restore: @escaping () -> Void,
                release: @escaping () -> Void = {}) {
        self.makeTransaction = makeTransaction
        self.restore = restore
        self.release = release
    }

    public var isDragging: Bool { phase == .dragging }

    public var isEnded: Bool {
        switch phase {
        case .settled, .restored: true
        case .dragging, .committing: false
        }
    }

    public var transaction: ClientTransactionID? {
        if case .committing(let id) = phase { id } else { nil }
    }

    /// Escape, no target, or a lost drag. Restores at once. No-op after the
    /// drag left `dragging`.
    public func cancel() {
        apply(UInt8(CMUX_TAB_DRAG_LIFECYCLE_CANCEL), current: false, ok: false)
    }

    /// Starts a commit and returns its transaction id, or nil when the drag
    /// already ended.
    public func beginCommit() -> ClientTransactionID? {
        guard cmux_tab_drag_lifecycle_step(code, UInt8(CMUX_TAB_DRAG_LIFECYCLE_BEGIN_COMMIT), 0, 0).begins_commit != 0
        else { return nil }
        let id = makeTransaction()
        phase = .committing(id)
        return id
    }

    /// Settles the commit `transaction`. `ok == false` restores the tab.
    /// Ignores other transactions and repeats.
    public func settle(_ transaction: ClientTransactionID, ok: Bool) {
        apply(UInt8(CMUX_TAB_DRAG_LIFECYCLE_SETTLE), current: self.transaction == transaction, ok: ok)
    }

    private var code: UInt8 {
        switch phase {
        case .dragging: UInt8(CMUX_TAB_DRAG_PHASE_DRAGGING)
        case .committing: UInt8(CMUX_TAB_DRAG_PHASE_COMMITTING)
        case .settled: UInt8(CMUX_TAB_DRAG_PHASE_SETTLED)
        case .restored: UInt8(CMUX_TAB_DRAG_PHASE_RESTORED)
        }
    }

    private func apply(_ event: UInt8, current: Bool, ok: Bool) {
        let step = cmux_tab_drag_lifecycle_step(code, event, current ? 1 : 0, ok ? 1 : 0)
        switch Int(step.phase) {
        case Int(CMUX_TAB_DRAG_PHASE_SETTLED): phase = .settled
        case Int(CMUX_TAB_DRAG_PHASE_RESTORED): phase = .restored
        default: break
        }
        if step.restore != 0 { restore() }
        if step.release != 0 { release() }
    }
}

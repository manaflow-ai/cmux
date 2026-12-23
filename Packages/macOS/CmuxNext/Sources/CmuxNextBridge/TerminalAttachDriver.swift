public import CmuxNextDaemon
public import Foundation
import CmuxNextCompat

/// One open daemon attachment as the driver uses it. Every command is a
/// synchronous, nonblocking send, so the driver applies effects in order
/// without hopping between tasks (state-audit.md T4).
public nonisolated protocol TerminalAttachLink: AnyObject, Sendable {
    /// `replay -> (output | resized | …)* -> closed`, finishing after `closed`.
    var events: AsyncStream<TerminalChannelEvent> { get }
    func sendInput(_ data: Data)
    /// Reports a new measurement without taking ownership of the grid.
    func sendResize(_ report: TerminalSizeReport)
    func resendCellPixels()
    /// Reports the current measurement, then claims canonical geometry.
    func sendClaim(reporting size: TerminalSizeReport)
    /// Take over: optionally sets the terminal's policy to last active, then reports `size` and claims.
    func sendTakeOver(reporting size: TerminalSizeReport, setLatest: Bool)
    /// The view hid or shows again; hidden, it keeps its lease and claim and stops counting toward the grid.
    func sendHidden(_ hidden: Bool)
    /// Asks for a fresh READY + history on this attach.
    func sendSnapshotRequest(reason: SnapshotRequestReason)
    /// Detaches and closes the connection; its `events` then finish.
    /// Idempotent.
    func detachNow()
}

/// Runs a ``TerminalAttachMachine`` against real attachments: one reducer
/// under one lock, one effect applier, and one pump per open link feeding a
/// bounded ``TerminalStepQueue``.
///
/// Effects are applied outside the lock but strictly in the order the
/// reducer produced them: whichever caller finds the applier idle drains the
/// outbox (including effects other threads add meanwhile) until it is empty.
/// Input, grid reports, visibility and close may therefore come from any
/// thread; their daemon commands still go out in reduction order.
public nonisolated final class TerminalAttachDriver<Link: TerminalAttachLink>: Sendable {
    public typealias Opener = @Sendable (TerminalSizeReport?) async throws -> Link
    public typealias Machine = TerminalAttachMachine<LinkRef>
    /// Sees every reduced event and the machine it produced, in reduction
    /// order, under the reducer's lock (the input journal). Must not block.
    public typealias Observer = @Sendable (Machine.Event, Machine) -> Void

    /// Identity wrapper so the pure machine can compare links.
    public struct LinkRef: Hashable, Sendable {
        public let link: Link
        public static func == (lhs: LinkRef, rhs: LinkRef) -> Bool { lhs.link === rhs.link }
        public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(link)) }
    }

    private struct Core {
        var machine: Machine
        var outbox: [Machine.Effect] = []
        var applying = false
        /// One task per attach attempt: opens the link, then pumps it.
        var tasks: [Int: Task<Void, Never>] = [:]
    }

    private let core: Mutex<Core>
    private let queue: TerminalStepQueue
    private let opener: Opener
    private let onFailure: @Sendable (any Error) -> Void
    private let onReattach: @Sendable (Int) -> Void
    private let observer: Observer?
    private let cursorDefault: TerminalCursorDefault
    private let backoffDelay: BackoffDelay
    private let onGridSent: GridSent?

    /// Told each grid this view sends to the PTY and whether the daemon will echo it (a grid other than
    /// the one the stream last announced, or one sent while an earlier echo is still due).
    public typealias GridSent = @Sendable (_ size: CellSize, _ expectsEcho: Bool) -> Void

    /// Waits before a re-attach that follows `failedReconnects` failed ones
    /// in a row (the App passes a capped ``Backoff``). Throws when cancelled.
    public typealias BackoffDelay = @Sendable (_ failedReconnects: Int) async throws -> Void

    /// `restoring`: the view attaches to a terminal that already runs; `creating`: to one the daemon has
    /// not confirmed yet (``TerminalAttachMachine/init(initialSize:visible:restoring:creating:)``).
    /// `onGridSent`: told each grid this view sends to the PTY (a claim or a take over of the live link),
    /// in reduction order under the reducer's lock, as the effect is queued (the applier sends it right
    /// after, in order); never a resize the machine dropped (no live link, hidden, or the grid it already
    /// holds). Must not block (the burst bench's trace).
    public init(
        initialSize: CellSize?,
        targetSize: CellSize? = nil,
        visible: Bool = true,
        restoring: Bool = false,
        creating: Bool = false,
        claimsOnAttach: Bool = false,
        outputHighWater: Int = 1 << 20,
        opener: @escaping Opener,
        onFailure: @escaping @Sendable (any Error) -> Void = { _ in },
        onReattach: @escaping @Sendable (_ attempt: Int) -> Void = { _ in },
        observer: Observer? = nil,
        cursorDefault: TerminalCursorDefault = .ghostty,
        backoffDelay: @escaping BackoffDelay = { _ in },
        onGridSent: GridSent? = nil
    ) {
        core = Mutex(Core(machine: Machine(initialSize: initialSize, targetSize: targetSize, visible: visible, restoring: restoring, creating: creating, claimsOnAttach: claimsOnAttach)))
        queue = TerminalStepQueue(highWater: outputHighWater)
        self.opener = opener
        self.onFailure = onFailure
        self.onReattach = onReattach
        self.observer = observer
        self.cursorDefault = cursorDefault
        self.backoffDelay = backoffDelay
        self.onGridSent = onGridSent
    }

    deinit {
        // Nothing can reach this driver any more: free whatever it holds.
        let effects = core.withLock { core -> [Machine.Effect] in
            let effects = core.outbox + core.machine.reduce(.close)
            core.outbox = []
            return effects
        }
        effects.forEach(apply)
    }

    // MARK: Consumer

    /// Next step for the view, or nil once the attachment ended for good.
    public func nextStep() async -> TerminalStreamPlan.Step? { await queue.next() }

    /// The view stopped consuming.
    public func cancelSteps() { queue.cancel() }

    // MARK: Events

    public func start() { send(.start) }
    public func input(_ data: Data) { send(.input(data)) }
    public func resize(_ size: TerminalSizeReport) { send(.resize(size)) }
    public func setVisible(_ visible: Bool) { send(.visibility(visible)) }
    /// The surface gained keyboard focus.
    public func focused() { send(.focused) }
    /// Take over from the "Sized for" chip.
    public func takeOver(setLatest: Bool) { send(.takeOver(setLatest: setLatest)) }
    /// The terminal or the daemon connection is back: a disconnected view
    /// re-attaches.
    public func reconnect() { send(.reconnect) }
    /// The daemon reports the terminal's process ended.
    public func processExited() { send(.processExited) }
    /// The daemon reports the terminal running again after a dead report.
    public func processRevived() { send(.processRevived) }
    public func close() { send(.close) }
    /// Closes, handing back the input queued while attaching (``TerminalAttachMachine/takeQueuedInput()``)
    /// instead of dropping it; taken and closed under one lock, so no key slips between the two.
    public func closeHandingOffInput() -> [Data] {
        var held: [Data] = []
        send(.close) { held = $0.machine.takeQueuedInput() }
        return held
    }
    /// The view's mirror cannot be trusted: ask the live link for READY + history (`snapshot-request`).
    /// `reason`: `gap` when its local history did not match the host's, `digest_mismatch` when its screen
    /// differs from the host's idle screen digest. Not a machine event: the link and its geometry stay as
    /// they are.
    public func requestResync(reason: SnapshotRequestReason = .gap) {
        core.withLock { $0.machine.liveLink }?.link.sendSnapshotRequest(reason: reason)
    }

    // MARK: Diagnostics

    public var machine: Machine { core.withLock { $0.machine } }
    public var bufferedOutputBytes: Int { queue.bufferedOutputBytes }

    // MARK: Reducer and applier

    private func send(_ event: Machine.Event, first: ((inout Core) -> Void)? = nil) {
        var batch = core.withLock { core -> [Machine.Effect] in
            first?(&core)
            let effects = core.machine.reduce(event)
            if let onGridSent { Self.reportGrids(effects, of: core.machine, to: onGridSent) }
            core.outbox += effects
            observer?(event, core.machine)
            guard !core.applying, !core.outbox.isEmpty else { return [] }
            core.applying = true
            defer { core.outbox = [] }
            return core.outbox
        }
        while !batch.isEmpty {
            batch.forEach(apply)
            batch = core.withLock { core -> [Machine.Effect] in
                guard !core.outbox.isEmpty else {
                    core.applying = false
                    return []
                }
                defer { core.outbox = [] }
                return core.outbox
            }
        }
    }

    private func apply(_ effect: Machine.Effect) {
        switch effect {
        case .open(let attempt, let size):
            if attempt > 1 { onReattach(attempt) }
            startAttempt(attempt, size: size, delay: nil)
        case .openAfterBackoff(let attempt, let size, let failedReconnects):
            onReattach(attempt)
            startAttempt(attempt, size: size, delay: failedReconnects)
        case .send(let ref, let data): ref.link.sendInput(data)
        case .report(let ref, let report): ref.link.sendResize(report)
        case .resendCellPixels(let ref): ref.link.resendCellPixels()
        case .claim(let ref, let size): ref.link.sendClaim(reporting: size)
        case .takeOver(let ref, let size, let setLatest): ref.link.sendTakeOver(reporting: size, setLatest: setLatest)
        case .hide(let ref): ref.link.sendHidden(true)
        case .unhide(let ref): ref.link.sendHidden(false)
        case .detach(let ref): ref.link.detachNow()
        case .status(let status): queue.pushControl(.status(status))
        case .finish:
            queue.finish()
            // A re-attach still waiting out its backoff must not open.
            let tasks = core.withLock { core in core.tasks.values }
            tasks.forEach { $0.cancel() }
        }
    }

    /// Reports the grids `effects` send (``GridSent``). A claim adds its grid to the machine's due echoes
    /// exactly when the daemon will echo it, so the last due echo names it then.
    private static func reportGrids(_ effects: [Machine.Effect], of machine: Machine, to report: GridSent) {
        for effect in effects {
            switch effect {
            case .claim(_, let size), .takeOver(_, let size, _): report(size.grid, machine.echoesDue.last == size.grid)
            default: continue
            }
        }
    }

    private func startAttempt(_ attempt: Int, size: TerminalSizeReport?, delay failedReconnects: Int?) {
        core.withLock { core in
            core.tasks[attempt] = Task.detached(priority: .userInitiated) {
                [owner = Owner(self), opener, backoffDelay, cursorDefault] in
                if let failedReconnects {
                    do {
                        try await backoffDelay(failedReconnects)
                    } catch {
                        owner.value?.finishTask(attempt)
                        return
                    }
                }
                await Self.run(owner: owner, opener: opener, attempt: attempt, size: size, cursorDefault: cursorDefault)
            }
        }
    }

    // MARK: Attempt task

    /// Opens one link, reports it, and pumps its stream until it ends. Holds
    /// the driver only weakly while waiting, so a dropped view frees its link.
    private static func run(owner: Owner, opener: Opener, attempt: Int, size: TerminalSizeReport?,
                            cursorDefault: TerminalCursorDefault) async {
        guard let ref = await open(owner: owner, opener: opener, attempt: attempt, size: size) else { return }
        var ended: TerminalChannelCloseReason = .connectionLost("attach stream ended")
        // Output bytes the view took since this link's replay, until they prove the link holds
        // (`.sustained`, once per link): nil before the replay and after it was sent.
        var sinceReplay: Int?
        var provenHealthy = false
        stream: for await event in ref.link.events {
            guard let queue = owner.value?.queue else { break stream }
            for step in TerminalStreamPlan.steps(for: event, cursorDefault: cursorDefault) {
                // A grid change reaches the machine before the view applies it, so the view
                // reads the geometry claim that grid leaves (`TerminalIO.appliesViewGrid`).
                switch step {
                case .grid(let columns, let rows): owner.value?.send(.gridAnnounced(ref, CellSize(cols: columns, rows: rows)))
                case .sharing(let state, let participant):
                    if let participant {
                        let ownership: Machine.Ownership = state.owners.contains(participant)
                            ? (state.owners.count == 1 ? .sole : .shared) : .elsewhere
                        owner.value?.send(.ownership(ref, ownership))
                    }
                case .snapshot(let frame) where frame.phase == .ready:
                    if let cols = frame.cols, let rows = frame.rows {
                        owner.value?.send(.gridAnnounced(ref, CellSize(cols: cols, rows: rows)))
                    }
                default: break
                }
                await queue.push(step)
                let isReplay: Bool = switch step {
                case .replay: true
                // A link's first READY is its replay; later ones are no-ops there.
                case .snapshot(let frame): frame.phase == .ready
                default: false
                }
                if isReplay {
                    owner.value?.send(.replayDelivered(ref))
                    if sinceReplay == nil, !provenHealthy { sinceReplay = 0 }
                }
                // Proof the link holds, once per link after its replay (`.sustained`): the view took
                // `sustainedOutputBytes` of output (pushed means taken: a view that falls behind stops
                // the pump here), or the daemon's idle digest reached it (sent once output has been
                // idle a while, in stream order, so the view caught up and the link stayed open: what
                // a quiet terminal shows instead of bytes).
                let proven: Bool
                switch step {
                case .output(let bytes):
                    guard let taken = sinceReplay.map({ $0 + bytes.count }) else { proven = false; break }
                    sinceReplay = taken
                    proven = taken >= Machine.sustainedOutputBytes
                case .digest: proven = sinceReplay != nil
                case .grid, .replay, .snapshot, .exited, .status, .sizing, .sharing: proven = false
                }
                if proven {
                    sinceReplay = nil
                    provenHealthy = true
                    owner.value?.send(.sustained(ref))
                }
            }
            if case .closed(let reason) = event {
                ended = reason
                break stream
            }
        }
        guard let driver = owner.value else {
            ref.link.detachNow()
            return
        }
        driver.send(.ended(ref, ended))
        driver.finishTask(attempt)
    }

    /// The accepted link, or nil when the open failed or the machine moved
    /// on (the reducer then detached it).
    private static func open(owner: Owner, opener: Opener, attempt: Int, size: TerminalSizeReport?) async -> LinkRef? {
        let link: Link
        do {
            link = try await opener(size)
        } catch {
            guard let driver = owner.value else { return nil }
            if !(error is CancellationError) { driver.onFailure(error) }
            // The daemon's own answer that the terminal no longer exists is definite; anything else may pass.
            driver.send(DaemonError.surfaceNotFound(error) ? .openRefused(attempt: attempt) : .openFailed(attempt: attempt))
            driver.finishTask(attempt)
            return nil
        }
        let ref = LinkRef(link: link)
        guard let driver = owner.value else {
            link.detachNow()
            return nil
        }
        driver.send(.opened(ref, attempt: attempt))
        let accepted = driver.core.withLock { core -> Bool in
            switch core.machine.phase {
            case .attaching(let pending), .reattaching(let pending): pending.link == ref
            default: false
            }
        }
        if !accepted { driver.finishTask(attempt) }
        return accepted ? ref : nil
    }

    /// Weak reference to the driver that attempt tasks hold.
    private struct Owner: @unchecked Sendable {
        // Written once at init; the referent is Sendable.
        weak var value: TerminalAttachDriver?
        init(_ value: TerminalAttachDriver) { self.value = value }
    }

    private func finishTask(_ attempt: Int) {
        _ = core.withLock { $0.tasks.removeValue(forKey: attempt) }
    }
}

/// The live link: a daemon byte-mode attachment on its own connection.
extension TerminalAttachment: TerminalAttachLink {
    public nonisolated func sendInput(_ data: Data) { enqueueInput(data) }
    public nonisolated func sendClaim(reporting size: TerminalSizeReport) { claimGeometry(measurement: size) }
    public nonisolated func sendTakeOver(reporting size: TerminalSizeReport, setLatest: Bool) { takeOver(reporting: size, setLatest: setLatest) }
    public nonisolated func sendSnapshotRequest(reason: SnapshotRequestReason) { requestSnapshot(reason: reason) }
}

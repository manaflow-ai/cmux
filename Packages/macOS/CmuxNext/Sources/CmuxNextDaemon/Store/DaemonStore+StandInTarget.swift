import Foundation

/// What made a stand-in pane, by which the daemon's pane that takes it over is found.
enum StandInOrigin: Hashable {
    /// A split's, New Column's or New Row's provisional pane: the daemon's pane carries its public pane id.
    case pane(String)
    /// Cmd-N's workspace's first pane: the daemon's workspace carries its key, and its pane that holds the
    /// first tab takes the stand-in over (under its own handle and model).
    case workspace(WorkspaceKey)
}

/// A create waiting in ``DaemonStore/daemonTarget(_:)`` for the daemon's pane of a stand-in whose own create is in
/// flight. The store resumes it from the reconcile that resolves it (``DaemonStore/resolveStandInWaits()``): every
/// event, snapshot, settlement and rejection passes there, so no timer is needed, and the wait is bounded by the
/// stand-in's own create (its reply, its failure or its connection's end).
struct StandInWait {
    /// Where a stand-in target stands.
    enum State: Equatable {
        /// The daemon's pane took the stand-in over.
        case adopted(PaneID)
        /// Its create is still in flight: the target is valid, the create waits.
        case opening
        /// Its create failed or was closed: the target was never made.
        case notCreated
    }

    let handle: PaneID
    let origin: StandInOrigin?
    let continuation: CheckedContinuation<PaneID, any Error>

    /// Where stand-in `handle` (made by `origin`) stands in `store` now.
    @MainActor static func state(of handle: PaneID, origin: StandInOrigin?, in store: DaemonStore) -> State {
        // The daemon's pane a pending close of this stand-in hides (``Intent/closeStandInPane(pane:paneID:workspace:)``)
        // is out of the visible records, yet it is what that close must name.
        if let hidden = CancelledCreation.hiddenDaemonPane(closing: handle, in: store) { return .adopted(hidden) }
        guard let origin else { return .notCreated }
        if let pane = ProvisionalSplit.daemonPane(of: origin, showing: handle, in: store), pane.rawValue < ProvisionalPane.firstHandle {
            return .adopted(pane)
        }
        return ProvisionalSplit.createInFlight(origin, in: store) ? .opening : .notCreated
    }
}

extension DaemonStore {
    /// ``daemonTarget(_:)`` for a create that sends only after other awaits (cmux#74465): a Cloud terminal made on its
    /// machine first, then shown as a tab of `handle`'s pane; a tab moved once its keep or its own create answered. What
    /// made stand-in `handle` is read now, in the turn the person pressed, while the stand-in's create is in the log: once
    /// that create left the log, a stand-in read later traces to no daemon pane (``PendingPaneNotCreated``).
    public func daemonTargetReadNow(_ handle: PaneID) -> @MainActor () async throws -> PaneID {
        guard ProvisionalPane.isStandIn(handle) else { return { handle } }
        let origin = standInTargets[handle] ?? ProvisionalSplit.standInOrigin(of: handle, in: self)
        return { [weak self] in
            guard let self else { throw PendingPaneNotCreated() }
            return try await daemonTarget(handle, origin: origin)
        }
    }

    /// The daemon's pane for stand-in `handle` made by `origin` (``daemonTarget(_:)``).
    func daemonTarget(_ handle: PaneID, origin: StandInOrigin?) async throws -> PaneID {
        switch StandInWait.state(of: handle, origin: origin, in: self) {
        case .adopted(let pane): return pane
        case .notCreated: throw PendingPaneNotCreated()
        case .opening: return try await waitForDaemonPane(of: handle, origin: origin)
        }
    }

    /// Waits until the daemon's pane takes stand-in `handle` over (``StandInWait``), off the caller's turn. A cancelled
    /// caller is resumed with the rest, when the stand-in's own create ends (that bounds the wait), and then stops.
    func waitForDaemonPane(of handle: PaneID, origin: StandInOrigin?) async throws -> PaneID {
        let pane = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PaneID, any Error>) in
            standInWaits.append(StandInWait(handle: handle, origin: origin, continuation: continuation))
        }
        try Task.checkCancellation()
        return pane
    }

    /// Resumes the creates whose stand-in the daemon's pane took over (in the order they were pressed) or whose
    /// stand-in's create ended without a pane; the rest keep waiting. Runs at the end of every reconcile.
    func resolveStandInWaits() {
        guard !standInWaits.isEmpty else { return }
        let waits = standInWaits
        standInWaits.removeAll()
        for wait in waits {
            switch StandInWait.state(of: wait.handle, origin: wait.origin, in: self) {
            case .opening: standInWaits.append(wait)
            case .adopted(let pane): wait.continuation.resume(returning: pane)
            case .notCreated: wait.continuation.resume(throwing: PendingPaneNotCreated())
            }
        }
    }

    /// An intent left the log: the workspace of a Cmd-N create that was not refused records the stand-in pane it took
    /// over and its first tab's daemon surface (``WorkspaceModel/tookOverStandIn``), for a create pressed on that
    /// stand-in that is sent after the hand-over (a window that still shows the stand-in for a frame).
    func noteIntentLeft(_ entry: PendingIntent, rejected: Bool) {
        if !rejected { intentLog.noteStandInSettled(entry) }
        // A close that leaves the log changes `closedLately` and `closePending` for its tabs: the tab lists publish
        // (`tabListRevision`), so a new tab's move waiting for one of them stops even when its `tab-closed` applied before
        // the reply. A refused close too: it gives no tab back when the daemon closed the tab.
        if case .closeTabs = entry.kind { index.noteTabOrderChanged() }
        guard !rejected, case .createWorkspace(let provisional, _) = entry.kind,
              let workspace = workspacesByKey[provisional.key], !workspace.isProvisional else { return }
        workspace.tookOverStandIn = (provisional.pane, entry.createdConfirmed ? entry.createdSurface : nil)
    }

    /// The Cmd-N workspace whose create succeeded and whose stand-in pane was `handle`. A walk of the workspaces, only
    /// for a stand-in handle no pending intent names (rare: a create sent after its stand-in's hand-over).
    func adoptedStandIn(_ handle: PaneID) -> WorkspaceKey? {
        workspaces.first { $0.tookOverStandIn?.pane == handle }?.key
    }

    /// The daemon's pane that took stand-in pane `handle` over (Cmd-N's first pane, a split's) once the records hold it; nil
    /// while the stand-in still shows, and for a pane that is no stand-in. A window shows Cmd-N's daemon pane under another
    /// layout id than its stand-in, so it hands the stand-in's selection to that pane's new controller by this.
    public func daemonPane(takingOver handle: PaneID) -> PaneID? {
        guard ProvisionalPane.isStandIn(handle), let origin = standInTargets[handle] ?? ProvisionalSplit.standInOrigin(of: handle, in: self),
              let pane = ProvisionalSplit.daemonPane(of: origin, showing: handle, in: self), !ProvisionalPane.isStandIn(pane) else { return nil }
        return pane
    }
}

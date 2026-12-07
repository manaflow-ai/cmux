import Foundation
import os

/// One net batch of daemon-mirror mutations flushed after a snapshot, event batch, intent, or
/// direct model update. Never emitted while `DaemonStore.overlayLifted == true`.
public struct DaemonDeltaBatch: Equatable, Sendable {
    public var workspacesAdded: Set<String> = []
    public var workspacesRemoved: Set<String> = []
    public var workspacesChanged: Set<String> = []
    public var workspaceOrderChanged = false
    public var panesChanged: Set<PaneID> = []
    public var tabsChanged: Set<String> = []
    public var fullReset = false

    public init() {}

    public var isEmpty: Bool {
        !fullReset && !workspaceOrderChanged && workspacesAdded.isEmpty && workspacesRemoved.isEmpty
            && workspacesChanged.isEmpty && panesChanged.isEmpty && tabsChanged.isEmpty
    }

    public var touchesWorkspaceList: Bool {
        fullReset || workspaceOrderChanged || !workspacesAdded.isEmpty || !workspacesRemoved.isEmpty
    }

    public mutating func merge(_ other: DaemonDeltaBatch) {
        if other.fullReset { fullReset = true }
        if other.workspaceOrderChanged { workspaceOrderChanged = true }
        workspacesAdded.formUnion(other.workspacesAdded)
        workspacesRemoved.formUnion(other.workspacesRemoved)
        workspacesChanged.formUnion(other.workspacesChanged)
        panesChanged.formUnion(other.panesChanged)
        tabsChanged.formUnion(other.tabsChanged)
    }
}

/// Cancellation token returned by ``DaemonEntityBus`` subscription methods.
/// Cancels automatically when released or when ``cancel()`` is called.
public final class DaemonBusToken: Sendable {
    let active: OSAllocatedUnfairLock<Bool>
    private let onCancel: (@MainActor @Sendable () -> Void)?

    init(active: OSAllocatedUnfairLock<Bool> = OSAllocatedUnfairLock(initialState: true),
         onCancel: (@MainActor @Sendable () -> Void)? = nil) {
        self.active = active
        self.onCancel = onCancel
    }

    public func cancel() {
        let wasActive = active.withLock { state -> Bool in
            defer { state = false }
            return state
        }
        guard wasActive, let onCancel else { return }
        // task-owner: token cancellation removes one listener map entry on main actor
        Task { @MainActor in onCancel() }
    }

    deinit { cancel() }
}

/// Keyed push-based entity delta bus owned by ``DaemonStore`` (Chrome ObserverList pattern).
/// Subscribers register for workspace-list changes, specific workspace/pane/tab IDs, or raw
/// net ``DaemonDeltaBatch`` flushes with zero Swift `Task`s and zero `withObservationTracking` frames.
@MainActor
public final class DaemonEntityBus {
    private struct Listener<Payload> {
        let active: OSAllocatedUnfairLock<Bool>
        let body: @MainActor (Payload) -> Void
    }

    private var nextID: UInt64 = 1
    private var deltaListeners: [UInt64: Listener<DaemonDeltaBatch>] = [:]
    private var listListeners: [UInt64: Listener<DaemonDeltaBatch>] = [:]
    private var workspaceListeners: [String: [UInt64: Listener<DaemonDeltaBatch>]] = [:]
    private var paneListeners: [PaneID: [UInt64: Listener<DaemonDeltaBatch>]] = [:]
    private var tabListeners: [String: [UInt64: Listener<DaemonDeltaBatch>]] = [:]

    private var heldDepth = 0
    private var suspendedDepth = 0
    private var pending = DaemonDeltaBatch()

    /// Number of flushed non-empty batches (tests & diagnostics).
    public private(set) var flushes: UInt64 = 0

    public init() {}

    nonisolated deinit {}

    public var hasListeners: Bool {
        !deltaListeners.isEmpty || !listListeners.isEmpty || !workspaceListeners.isEmpty
            || !paneListeners.isEmpty || !tabListeners.isEmpty
    }

    /// Subscribes to every flushed net ``DaemonDeltaBatch``.
    @discardableResult
    public func onDeltas(_ handler: @escaping @MainActor (DaemonDeltaBatch) -> Void) -> DaemonBusToken {
        let id = allocateID()
        let active = OSAllocatedUnfairLock(initialState: true)
        deltaListeners[id] = Listener(active: active, body: handler)
        return DaemonBusToken(active: active) { [weak self] in self?.deltaListeners[id] = nil }
    }

    /// Subscribes only when workspaces are added, removed, reordered, or fully reset.
    @discardableResult
    public func onWorkspaceList(_ handler: @escaping @MainActor (DaemonDeltaBatch) -> Void) -> DaemonBusToken {
        let id = allocateID()
        let active = OSAllocatedUnfairLock(initialState: true)
        listListeners[id] = Listener(active: active, body: handler)
        return DaemonBusToken(active: active) { [weak self] in self?.listListeners[id] = nil }
    }

    /// Subscribes only to deltas affecting `workspaceID` (or a `fullReset`).
    @discardableResult
    public func onWorkspace(_ workspaceID: String, _ handler: @escaping @MainActor (DaemonDeltaBatch) -> Void) -> DaemonBusToken {
        let id = allocateID()
        let active = OSAllocatedUnfairLock(initialState: true)
        workspaceListeners[workspaceID, default: [:]][id] = Listener(active: active, body: handler)
        return DaemonBusToken(active: active) { [weak self] in
            self?.workspaceListeners[workspaceID]?[id] = nil
            if self?.workspaceListeners[workspaceID]?.isEmpty == true { self?.workspaceListeners[workspaceID] = nil }
        }
    }

    /// Subscribes only to deltas affecting `pane` (or a `fullReset`).
    @discardableResult
    public func onPane(_ pane: PaneID, _ handler: @escaping @MainActor (DaemonDeltaBatch) -> Void) -> DaemonBusToken {
        let id = allocateID()
        let active = OSAllocatedUnfairLock(initialState: true)
        paneListeners[pane, default: [:]][id] = Listener(active: active, body: handler)
        return DaemonBusToken(active: active) { [weak self] in
            self?.paneListeners[pane]?[id] = nil
            if self?.paneListeners[pane]?.isEmpty == true { self?.paneListeners[pane] = nil }
        }
    }

    /// Subscribes only to deltas affecting `tabID` (or a `fullReset`).
    @discardableResult
    public func onTab(_ tabID: String, _ handler: @escaping @MainActor (DaemonDeltaBatch) -> Void) -> DaemonBusToken {
        let id = allocateID()
        let active = OSAllocatedUnfairLock(initialState: true)
        tabListeners[tabID, default: [:]][id] = Listener(active: active, body: handler)
        return DaemonBusToken(active: active) { [weak self] in
            self?.tabListeners[tabID]?[id] = nil
            if self?.tabListeners[tabID]?.isEmpty == true { self?.tabListeners[tabID] = nil }
        }
    }

    // MARK: Journal & Flush

    func beginHold() { heldDepth += 1 }

    func endHoldAndFlush() {
        guard heldDepth > 0 else { return }
        heldDepth -= 1
        if heldDepth == 0 { flushPending() }
    }

    func withRecordingSuspended<T>(_ body: () -> T) -> T {
        suspendedDepth += 1
        defer { suspendedDepth -= 1 }
        return body()
    }

    func record(_ edit: (inout DaemonDeltaBatch) -> Void) {
        guard suspendedDepth == 0 else { return }
        if heldDepth > 0 {
            edit(&pending)
            return
        }
        var batch = DaemonDeltaBatch()
        edit(&batch)
        emit(batch)
    }

    func recordFullReset() {
        record { $0.fullReset = true }
    }

    func recordPaneChanged(_ pane: PaneID, workspace: String?) {
        record { batch in
            batch.panesChanged.insert(pane)
            if let workspace { batch.workspacesChanged.insert(workspace) }
        }
    }

    func recordTabChanged(_ tabID: String, pane: PaneID?, workspace: String?) {
        record { batch in
            batch.tabsChanged.insert(tabID)
            if let pane { batch.panesChanged.insert(pane) }
            if let workspace { batch.workspacesChanged.insert(workspace) }
        }
    }

    func recordWorkspaceListDiff(from old: [WorkspaceModel], to new: [WorkspaceModel]) {
        guard !old.sharesStorage(with: new) else { return }
        let oldIDs = Set(old.map(\.id))
        let newIDs = Set(new.map(\.id))
        let added = newIDs.subtracting(oldIDs)
        let removed = oldIDs.subtracting(newIDs)
        let orderChanged = added.isEmpty && removed.isEmpty && !old.elementsEqual(new, by: ===)
        guard !added.isEmpty || !removed.isEmpty || orderChanged else { return }
        record { batch in
            batch.workspacesAdded.formUnion(added)
            batch.workspacesRemoved.formUnion(removed)
            if orderChanged { batch.workspaceOrderChanged = true }
        }
    }

    private func flushPending() {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = DaemonDeltaBatch()
        emit(batch)
    }

    private func emit(_ batch: DaemonDeltaBatch) {
        guard !batch.isEmpty else { return }
        flushes &+= 1
        guard hasListeners else { return }
        // Snapshot each listener map BEFORE invoking callbacks so reentrant registrations or
        // nested emits never violate Swift exclusivity (`Simultaneous accesses`).
        deliver(batch, snapshot: Array(deltaListeners)) { dead in
            for id in dead { deltaListeners[id] = nil }
        }
        if batch.touchesWorkspaceList {
            deliver(batch, snapshot: Array(listListeners)) { dead in
                for id in dead { listListeners[id] = nil }
            }
        }
        if batch.fullReset {
            for key in Array(workspaceListeners.keys) { deliverWorkspace(batch, key: key) }
            for key in Array(paneListeners.keys) { deliverPane(batch, key: key) }
            for key in Array(tabListeners.keys) { deliverTab(batch, key: key) }
            return
        }
        let workspaces = batch.workspacesAdded.union(batch.workspacesRemoved).union(batch.workspacesChanged)
        for id in workspaces where workspaceListeners[id] != nil { deliverWorkspace(batch, key: id) }
        for pane in batch.panesChanged where paneListeners[pane] != nil { deliverPane(batch, key: pane) }
        for tab in batch.tabsChanged where tabListeners[tab] != nil { deliverTab(batch, key: tab) }
    }

    private func deliver(_ batch: DaemonDeltaBatch, snapshot: [(UInt64, Listener<DaemonDeltaBatch>)], prune: ([UInt64]) -> Void) {
        guard !snapshot.isEmpty else { return }
        var dead: [UInt64] = []
        for (id, listener) in snapshot {
            if listener.active.withLock({ $0 }) { listener.body(batch) } else { dead.append(id) }
        }
        if !dead.isEmpty { prune(dead) }
    }

    private func deliverWorkspace(_ batch: DaemonDeltaBatch, key: String) {
        guard let map = workspaceListeners[key] else { return }
        deliver(batch, snapshot: Array(map)) { dead in
            guard var current = workspaceListeners[key] else { return }
            for id in dead { current[id] = nil }
            workspaceListeners[key] = current.isEmpty ? nil : current
        }
    }

    private func deliverPane(_ batch: DaemonDeltaBatch, key: PaneID) {
        guard let map = paneListeners[key] else { return }
        deliver(batch, snapshot: Array(map)) { dead in
            guard var current = paneListeners[key] else { return }
            for id in dead { current[id] = nil }
            paneListeners[key] = current.isEmpty ? nil : current
        }
    }

    private func deliverTab(_ batch: DaemonDeltaBatch, key: String) {
        guard let map = tabListeners[key] else { return }
        deliver(batch, snapshot: Array(map)) { dead in
            guard var current = tabListeners[key] else { return }
            for id in dead { current[id] = nil }
            tabListeners[key] = current.isEmpty ? nil : current
        }
    }

    private func allocateID() -> UInt64 {
        let id = nextID
        nextID &+= 1
        return id
    }
}

import Foundation
import Observation
import os

/// A live registration returned by ``SettingsPrefSlices/onChange(_:initial:_:)`` or
/// ``SettingsPrefSlices/onAppliedChange(_:initial:_:)``. Cancels automatically when released
/// or when ``cancel()`` is called.
public final class SettingsPrefToken: Sendable {
    let active: OSAllocatedUnfairLock<Bool>
    private let onCancel: (@MainActor @Sendable () -> Void)?

    init(active: OSAllocatedUnfairLock<Bool> = OSAllocatedUnfairLock(initialState: true),
         onCancel: (@MainActor @Sendable () -> Void)? = nil) {
        self.active = active
        self.onCancel = onCancel
    }

    /// Stops future callbacks. Safe to call from any thread.
    public func cancel() {
        let wasActive = active.withLock { state -> Bool in
            defer { state = false }
            return state
        }
        guard wasActive, let onCancel else { return }
        // task-owner: token cancellation removes one handler map entry on main actor
        Task { @MainActor in onCancel() }
    }

    deinit { cancel() }
}

/// Chrome `PrefChangeRegistrar`-style group of per-key settings subscriptions.
/// Dropping the registrar or calling ``removeAll()`` cancels every registered observer.
@MainActor
public final class SettingsPrefRegistrar {
    private var tokens: [SettingsPrefToken] = []

    public init() {}

    /// Registers a direct per-key callback on `controller.snapshot`.
    public func onChange<Value: Equatable>(
        _ controller: SettingsController,
        _ keyPath: KeyPath<CmuxConfigSnapshot, Value>,
        initial: Bool = true,
        _ handler: @escaping @MainActor (Value) -> Void
    ) {
        tokens.append(controller.prefs.onChange(keyPath, initial: initial, handler))
    }

    /// Registers a direct per-key callback on `controller.applied` (loaded + live preview).
    public func onAppliedChange<Value: Equatable>(
        _ controller: SettingsController,
        _ keyPath: KeyPath<CmuxConfigSnapshot, Value>,
        initial: Bool = true,
        _ handler: @escaping @MainActor (Value) -> Void
    ) {
        tokens.append(controller.prefs.onAppliedChange(keyPath, initial: initial, handler))
    }

    public func add(_ token: SettingsPrefToken) { tokens.append(token) }

    public func removeAll() {
        let current = tokens
        tokens.removeAll()
        for token in current { token.cancel() }
    }

    nonisolated deinit {}
}

/// Per-KeyPath table of fine-grained `@Observable` slices + direct callback registrations owned by
/// ``SettingsController`` (Chrome `PrefChangeRegistrar` pattern). Unrelated settings edits never wake
/// readers subscribed to a different key.
@MainActor
public final class SettingsPrefSlices {
    @MainActor
    private protocol SliceUpdating: AnyObject {
        func refresh(from snapshot: CmuxConfigSnapshot)
    }

    @Observable
    @MainActor
    final class SliceCell<Value: Equatable>: SliceUpdating {
        private(set) var value: Value
        @ObservationIgnored private let keyPath: KeyPath<CmuxConfigSnapshot, Value>
        @ObservationIgnored private var nextID: UInt64 = 1
        @ObservationIgnored private var handlers: [UInt64: (active: OSAllocatedUnfairLock<Bool>, body: @MainActor (Value) -> Void)] = [:]

        init(keyPath: KeyPath<CmuxConfigSnapshot, Value>, initial: Value) {
            self.keyPath = keyPath
            self.value = initial
        }

        nonisolated deinit {}

        func refresh(from snapshot: CmuxConfigSnapshot) {
            let next = snapshot[keyPath: keyPath]
            guard next != value else { return }
            value = next
            guard !handlers.isEmpty else { return }
            var dead: [UInt64] = []
            for (id, entry) in Array(handlers) {
                if entry.active.withLock({ $0 }) {
                    entry.body(next)
                } else {
                    dead.append(id)
                }
            }
            for id in dead { handlers[id] = nil }
        }

        func subscribe(initial: Bool, _ handler: @escaping @MainActor (Value) -> Void) -> SettingsPrefToken {
            let id = nextID
            nextID &+= 1
            let active = OSAllocatedUnfairLock(initialState: true)
            let token = SettingsPrefToken(active: active) { [weak self] in self?.handlers[id] = nil }
            handlers[id] = (active, handler)
            if initial { handler(value) }
            return token
        }
    }

    private var rawSnapshot: CmuxConfigSnapshot = .empty
    private var rawPreviewSnapshot: CmuxConfigSnapshot?
    private var snapshotCells: [PartialKeyPath<CmuxConfigSnapshot>: any SliceUpdating] = [:]
    private var appliedCells: [PartialKeyPath<CmuxConfigSnapshot>: any SliceUpdating] = [:]

    public init() {}

    nonisolated deinit {}

    /// Reads one setting key from loaded `snapshot` without subscribing to the entire snapshot.
    public func slice<Value: Equatable>(_ keyPath: KeyPath<CmuxConfigSnapshot, Value>) -> Value {
        cell(for: keyPath, in: &snapshotCells, from: rawSnapshot).value
    }

    /// Reads one setting key from `applied` (preview if active, else loaded `snapshot`).
    public func appliedSlice<Value: Equatable>(_ keyPath: KeyPath<CmuxConfigSnapshot, Value>) -> Value {
        cell(for: keyPath, in: &appliedCells, from: rawPreviewSnapshot ?? rawSnapshot).value
    }

    /// Direct per-key callback subscription on loaded `snapshot` (zero Swift Tasks).
    @discardableResult
    public func onChange<Value: Equatable>(
        _ keyPath: KeyPath<CmuxConfigSnapshot, Value>,
        initial: Bool = true,
        _ handler: @escaping @MainActor (Value) -> Void
    ) -> SettingsPrefToken {
        cell(for: keyPath, in: &snapshotCells, from: rawSnapshot).subscribe(initial: initial, handler)
    }

    /// Direct per-key callback subscription on `applied` (loaded + live preview).
    @discardableResult
    public func onAppliedChange<Value: Equatable>(
        _ keyPath: KeyPath<CmuxConfigSnapshot, Value>,
        initial: Bool = true,
        _ handler: @escaping @MainActor (Value) -> Void
    ) -> SettingsPrefToken {
        cell(for: keyPath, in: &appliedCells, from: rawPreviewSnapshot ?? rawSnapshot).subscribe(initial: initial, handler)
    }

    func sync(loaded: CmuxConfigSnapshot, preview: CmuxConfigSnapshot?) {
        rawSnapshot = loaded
        rawPreviewSnapshot = preview
        // Snapshot cells before invoking callbacks so reentrant `slice`/`onChange` calls
        // never violate Swift exclusivity on `snapshotCells` / `appliedCells`.
        for cell in Array(snapshotCells.values) { cell.refresh(from: loaded) }
        for cell in Array(appliedCells.values) { cell.refresh(from: preview ?? loaded) }
    }

    func syncPreview(_ preview: CmuxConfigSnapshot?) {
        rawPreviewSnapshot = preview
        for cell in Array(appliedCells.values) { cell.refresh(from: preview ?? rawSnapshot) }
    }

    private func cell<Value: Equatable>(
        for keyPath: KeyPath<CmuxConfigSnapshot, Value>,
        in table: inout [PartialKeyPath<CmuxConfigSnapshot>: any SliceUpdating],
        from snapshot: CmuxConfigSnapshot
    ) -> SliceCell<Value> {
        if let existing = table[keyPath] as? SliceCell<Value> { return existing }
        let created = SliceCell(keyPath: keyPath, initial: snapshot[keyPath: keyPath])
        table[keyPath] = created
        return created
    }
}

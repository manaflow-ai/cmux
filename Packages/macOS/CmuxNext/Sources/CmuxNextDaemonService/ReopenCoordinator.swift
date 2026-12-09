public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextDaemon
import Foundation
import Observation

/// Coordinates `Cmd+Shift+T` (and History / Undo reopen) across rapid keypress bursts and
/// in-flight closes (`close-surface`, `close-tabs`, `close-workspace`, `close-screen`).
///
/// Solves three races without keeping a second copy of closed history (reopen-closed.md):
/// 1. **Rapid `Cmd+Shift+T` burst duplicate reopen:** claims each `ClosedItem.id` synchronously
///    in the press's turn until `session.events` drops it from `daemon.store.closedItems`, so
///    rapid presses pick distinct items instead of repeating the newest id (`resource.not_found`).
/// 2. **Per-daemon LIFO reopen order:** chains `closed.reopen` RPCs per machine in press order
///    so reopening split panes and tabs restores neighbor panes and indices deterministically.
/// 3. **Immediate `Cmd+W` / `Cmd+Shift+W` -> `Cmd+Shift+T` stale reopen:** tracks in-flight
///    closes per machine and waits for their newly recorded `ClosedItem`(s) to reach
///    `daemon.store.closedItems` before picking the newest closed item.
@MainActor
public final class ReopenCoordinator {
    public struct CloseToken: Equatable, Sendable {
        fileprivate let id: UInt64
        fileprivate let machineID: String
        fileprivate let expectRecord: Bool
    }

    private struct ClaimKey: Hashable {
        var machineID: String
        var itemID: String
    }

    private enum ClaimState {
        case inFlight
        case awaitingRemoval
    }

    private struct MachineCloseState {
        var activeTokens: Set<UInt64> = []
        var baselineIDs: Set<String> = []
        var completedExpectingRecord: Int = 0
    }

    /// Maximum time to wait for a new `ClosedItem` delta after a close RPC already succeeded
    /// (covers closes that legitimately write no history record, e.g. private tabs or ephemeral workspaces).
    public var recordArrivalTimeout: Duration

    private var claims: [ClaimKey: ClaimState] = [:]
    private var nextCloseTokenID: UInt64 = 0
    private var closesByMachine: [String: MachineCloseState] = [:]
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var reopenLanes: [String: Task<Void, Never>] = [:]
    var nextCloseSizingWaiterID: UInt64 = 0
    var activeCloseSizing: [String: Int] = [:]
    var activeTabReopens: [String: Int] = [:]
    var closeSizingWaiters: [String: [(id: UInt64, continuation: CheckedContinuation<Void, Never>)]] = [:]
    private var queuedReopenCount: Int = 0
    private var queuedReopenTail: Task<Void, Never>?

    public init(recordArrivalTimeout: Duration = .milliseconds(200)) {
        self.recordArrivalTimeout = recordArrivalTimeout
    }

    // MARK: - In-flight reopen claims

    /// True while `itemID` on `machineID` is being reopened or waiting for `session.events` to drop it.
    public func isClaimed(machineID: String, itemID: String) -> Bool {
        claims[ClaimKey(machineID: machineID, itemID: itemID)] != nil
    }

    /// Drops `.awaitingRemoval` claims for `machineID` once `liveClosedIDs` no longer lists them.
    public func pruneRemoved(machineID: String, liveClosedIDs: Set<String>) {
        guard !claims.isEmpty else { return }
        claims = claims.filter { key, state in
            guard key.machineID == machineID, state == .awaitingRemoval else { return true }
            return liveClosedIDs.contains(key.itemID)
        }
    }

    /// Synchronously claims `itemID` on `machineID` for a reopen; returns false if already claimed.
    @discardableResult
    public func tryClaim(machineID: String, itemID: String) -> Bool {
        let key = ClaimKey(machineID: machineID, itemID: itemID)
        guard claims[key] == nil else { return false }
        claims[key] = .inFlight
        return true
    }

    /// Completes a claim after `closed.reopen` finishes.
    /// - Parameters:
    ///   - succeeded: True when `closed.reopen` succeeded or returned `resource.not_found` (already gone on daemon).
    ///   - stillPresent: Whether `daemon.store.closedItems` still contains `itemID` right now.
    public func finishClaim(machineID: String, itemID: String, succeeded: Bool, stillPresent: Bool) {
        let key = ClaimKey(machineID: machineID, itemID: itemID)
        if succeeded, stillPresent {
            claims[key] = .awaitingRemoval
        } else {
            claims.removeValue(forKey: key)
        }
    }

    // MARK: - Per-daemon LIFO reopen lane

    /// Runs `operation` after any earlier `closed.reopen` RPC on `machineID` has received its reply,
    /// preserving LIFO restoration order for split panes and tab indices without blocking other machines.
    public func runOnReopenLane<T: Sendable>(
        machineID: String,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let previous = reopenLanes[machineID]
        // task-owner: ReopenCoordinator.reopenLanes (cleared in defer when lane finishes)
        let waiter = Task<Void, Never> { await previous?.value }
        // Hold the lane until `operation` returns (reply received or error thrown).
        let (doneStream, doneContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // task-owner: ReopenCoordinator.reopenLanes (finished in defer when operation returns)
        let current = Task<Void, Never> {
            await waiter.value
            for await _ in doneStream { break }
        }
        reopenLanes[machineID] = current
        await waiter.value
        defer {
            doneContinuation.yield(())
            doneContinuation.finish()
            if reopenLanes[machineID] == current {
                reopenLanes.removeValue(forKey: machineID)
            }
        }
        return try await operation()
    }

    // MARK: - In-flight close barrier

    /// True while any close RPC (or its `closedItems` delta arrival) is still pending.
    public var hasPendingCloses: Bool {
        closesByMachine.values.contains { !$0.activeTokens.isEmpty }
    }

    /// True while an earlier `Cmd+Shift+T` press is already queued behind pending closes.
    public var hasQueuedReopens: Bool {
        queuedReopenCount > 0
    }

    /// True when `Cmd+Shift+T` should wait in FIFO order instead of picking synchronously right now.
    public var shouldQueueReopen: Bool {
        hasPendingCloses || hasQueuedReopens
    }

    /// Registers an in-flight close synchronously in the close gesture's turn.
    @discardableResult
    public func beginClose(on daemon: DaemonService, expectRecord: Bool = true) -> CloseToken {
        beginClose(
            machineID: daemon.machineID,
            closedIDs: Set(daemon.store.closedItems.map(\.id)),
            expectRecord: expectRecord && daemon.store.servesStateResources
        )
    }

    /// Testable entry point for registering an in-flight close with explicit closed-history ids.
    @discardableResult
    public func beginClose(machineID: String, closedIDs: Set<String>, expectRecord: Bool = true) -> CloseToken {
        nextCloseTokenID &+= 1
        let token = CloseToken(id: nextCloseTokenID, machineID: machineID, expectRecord: expectRecord)
        var state = closesByMachine[machineID] ?? MachineCloseState()
        if state.activeTokens.isEmpty {
            state.baselineIDs = closedIDs
            state.completedExpectingRecord = 0
        }
        state.activeTokens.insert(token.id)
        closesByMachine[machineID] = state
        return token
    }

    /// Marks `token`'s close RPC finished. When it succeeded and is expected to write a closed-history
    /// entry, briefly waits (event-driven via `SessionStateStore.closedRevision`, capped by
    /// `recordArrivalTimeout`) for the newly recorded `ClosedItem` to reach `daemon.store.closedItems`.
    public func endClose(_ token: CloseToken, on daemon: DaemonService, succeeded: Bool) async {
        await endClose(
            token,
            succeeded: succeeded,
            currentClosedIDs: { Set(daemon.store.closedItems.map(\.id)) },
            waitForClosedChange: { [weak daemon] isReady in
                guard let daemon else { return }
                await self.waitForClosedArrival(timeout: self.recordArrivalTimeout, daemon: daemon, isReady: isReady)
            }
        )
    }

    /// Testable entry point for finishing an in-flight close.
    public func endClose(
        _ token: CloseToken,
        succeeded: Bool,
        currentClosedIDs: @escaping @MainActor () -> Set<String>,
        waitForClosedChange: @MainActor (@escaping @MainActor () -> Bool) async -> Void
    ) async {
        guard var state = closesByMachine[token.machineID], state.activeTokens.contains(token.id) else { return }
        if succeeded, token.expectRecord {
            state.completedExpectingRecord += 1
            let targetCount = state.completedExpectingRecord
            let baseline = state.baselineIDs
            closesByMachine[token.machineID] = state
            let isReady: @MainActor () -> Bool = {
                currentClosedIDs().subtracting(baseline).count >= targetCount
            }
            if !isReady() {
                await waitForClosedChange(isReady)
            }
        }
        guard var updated = closesByMachine[token.machineID] else { return }
        updated.activeTokens.remove(token.id)
        if updated.activeTokens.isEmpty {
            closesByMachine.removeValue(forKey: token.machineID)
        } else {
            closesByMachine[token.machineID] = updated
        }
        if !hasPendingCloses {
            resumeCloseWaiters()
        }
    }

    /// Waits until every currently in-flight close has completed (and delivered its closed record).
    public func waitForPendingCloses() async {
        guard hasPendingCloses else { return }
        await withCheckedContinuation { continuation in
            if !hasPendingCloses {
                continuation.resume()
            } else {
                closeWaiters.append(continuation)
            }
        }
    }

    /// Runs a queued reopen step in strict FIFO press order after any pending closes settle.
    /// `pickAndClaim` runs on the main actor and returns an optional async work closure (e.g.
    /// the `closed.reopen` RPC) that continues after releasing the next queued press to pick.
    public func enqueueReopen<Result: Sendable>(
        pickAndClaim: @escaping @MainActor () -> (@MainActor () async -> Result)?,
        fallback: @escaping @MainActor () -> Result
    ) async -> Result {
        queuedReopenCount += 1
        let previous = queuedReopenTail
        let (pickedStream, pickedContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // task-owner: ReopenCoordinator.queuedReopenTail (finished once this press finishes picking)
        let gate = Task<Void, Never> {
            await previous?.value
            for await _ in pickedStream { break }
        }
        queuedReopenTail = gate

        await previous?.value
        await waitForPendingCloses()

        let work = pickAndClaim()
        queuedReopenCount -= 1
        pickedContinuation.yield(())
        pickedContinuation.finish()
        if queuedReopenTail == gate {
            queuedReopenTail = nil
        }
        if let work {
            return await work()
        }
        return fallback()
    }

    /// Runs a daemon close operation while holding a pending-close barrier so immediate `Cmd+Shift+T` waits for it.
    public func runTrackedClose(
        on daemon: DaemonService,
        label: String,
        expectRecord: Bool = true,
        run: @escaping DaemonCommandBody
    ) -> ActionWork {
        let token = beginClose(on: daemon, expectRecord: expectRecord)
        // task-owner: caller tracks returned ActionWork in ActionRegistry
        return Task {
            let ok = await daemon.run(label, run)
            await endClose(token, on: daemon, succeeded: ok)
            return ok ? nil : "\(label) failed (see the app log)"
        }
    }

    /// Collects closed items of `kinds` across `daemons` newest-first, avoiding O(N log N) sorting for a single daemon.
    /// When `excludingClaimed` is true, prunes claims removed by `session.events` and skips items still claimed.
    public func collectEntries<Entry>(
        from daemons: [DaemonService],
        kinds: Set<ClosedItem.Kind>,
        excludingClaimed: Bool,
        make: (ClosedItem, DaemonService) -> Entry,
        closedAtMs: (Entry) -> UInt64
    ) -> [Entry] {
        let serving = daemons.filter(\.store.servesStateResources)
        var result: [Entry] = []
        for daemon in serving {
            let items = daemon.store.closedItems
            if excludingClaimed { pruneRemoved(machineID: daemon.machineID, liveClosedIDs: Set(items.map(\.id))) }
            for item in items where kinds.contains(item.kind) {
                if excludingClaimed, isClaimed(machineID: daemon.machineID, itemID: item.id) { continue }
                result.append(make(item, daemon))
            }
        }
        return serving.count > 1 ? result.sorted { closedAtMs($0) > closedAtMs($1) } : result
    }

    /// Dispatches a reopen-newest action: synchronously when idle, or FIFO-queued behind pending closes/reopens.
    /// `shown` runs in the turn that claims the entry, before the reopen is sent: the caller's own turn when idle
    /// (what the reopen shows in the key's frame, tab-close/reopen-in-turn). Its result goes to `performClaimed`.
    public func dispatchReopen<Entry, Shown>(
        track: (ActionWork) -> Void,
        pick: @escaping @MainActor () -> Entry?,
        key: @escaping @MainActor (Entry) -> (machineID: String, itemID: String),
        shown: @escaping @MainActor (Entry) -> Shown,
        performClaimed: @escaping @MainActor (Entry, Shown) async -> ActionWorkFailure?,
        onEmpty: @escaping @MainActor () -> ActionWorkFailure?
    ) {
        guard shouldQueueReopen else {
            guard let entry = pick() else { _ = onEmpty(); return }
            let pair = key(entry)
            guard tryClaim(machineID: pair.machineID, itemID: pair.itemID) else { return }
            let shown = shown(entry)
            // task-owner: caller tracks returned ActionWork in ActionRegistry
            track(Task { await performClaimed(entry, shown) })
            return
        }
        // task-owner: caller tracks returned ActionWork in ActionRegistry
        track(Task {
            await enqueueReopen(
                pickAndClaim: {
                    guard let entry = pick() else { return nil }
                    let pair = key(entry)
                    guard self.tryClaim(machineID: pair.machineID, itemID: pair.itemID) else { return nil }
                    let shown = shown(entry)
                    return { await performClaimed(entry, shown) }
                },
                fallback: onEmpty
            )
        })
    }

    private func resumeCloseWaiters() {
        let waiters = closeWaiters
        closeWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForClosedArrival(
        timeout: Duration,
        daemon: DaemonService,
        isReady: @escaping @MainActor () -> Bool
    ) async {
        let connectionState = daemon.store.connectionState
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var finished = false
            var observerTask: Task<Void, Never>?
            var timeoutTask: Task<Void, Never>?
            let finish: @MainActor () -> Void = {
                guard !finished else { return }
                finished = true
                observerTask?.cancel()
                timeoutTask?.cancel()
                continuation.resume()
            }
            // task-owner: ReopenCoordinator.waitForClosedArrival (cancelled on first arrival or timeout); event-driven
            // main-hop-allow: one per in-flight close; waits off-frame on SessionStateStore.closedRevision and resumes one continuation
            observerTask = Task {
                let stream = ObservationStream {
                    _ = daemon.store.session.closedRevision
                    return isReady() || daemon.store.connectionState != connectionState
                }
                for await ready in stream where ready {
                    finish()
                    return
                }
                finish()
            }
            // task-owner: ReopenCoordinator.waitForClosedArrival (bounded safety cap for unrecorded closes)
            // main-hop-allow: one-shot cap per in-flight close when no closed-history delta arrives; resumes one continuation
            timeoutTask = Task {
                // wakeup-allow: one-shot cap when a close writes no closed-history record
                try? await Task.sleep(for: timeout)
                finish()
            }
        }
    }
}

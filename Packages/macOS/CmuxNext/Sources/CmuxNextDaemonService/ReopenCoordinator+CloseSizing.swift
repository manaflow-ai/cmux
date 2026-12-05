import Foundation

extension ReopenCoordinator {
    /// True while a tab reopen is executing on `machineID` and late close-equalization
    /// sizing commands must be dropped instead of overwriting restored ratios.
    public func isReopeningTabs(machineID: String) -> Bool {
        activeTabReopens[machineID, default: 0] > 0
    }

    /// Marks a tab reopen in flight on `machineID`; pair with ``endTabReopen(machineID:)``.
    public func beginTabReopen(machineID: String) {
        activeTabReopens[machineID, default: 0] += 1
    }

    /// Ends one in-flight tab reopen on `machineID`.
    public func endTabReopen(machineID: String) {
        let remaining = max(0, activeTabReopens[machineID, default: 0] - 1)
        if remaining == 0 {
            activeTabReopens.removeValue(forKey: machineID)
        } else {
            activeTabReopens[machineID] = remaining
        }
    }

    /// Registers an in-flight close-equalization sizing RPC on `machineID` so a rapid
    /// `Cmd+Shift+T` waits for it instead of racing ahead and having its restored split
    /// ratios overwritten by stale close-equalization sizes.
    public func beginCloseSizing(machineID: String) {
        activeCloseSizing[machineID, default: 0] += 1
    }

    /// Marks one close-equalization sizing RPC on `machineID` finished and resumes any
    /// waiting reopen when the last one completes.
    public func endCloseSizing(machineID: String) {
        let remaining = max(0, activeCloseSizing[machineID, default: 0] - 1)
        if remaining == 0 {
            activeCloseSizing.removeValue(forKey: machineID)
            let waiters = closeSizingWaiters.removeValue(forKey: machineID) ?? []
            for waiter in waiters { waiter.continuation.resume() }
        } else {
            activeCloseSizing[machineID] = remaining
        }
    }

    /// Waits (event-driven, cancellation-aware) until every currently in-flight close-sizing
    /// RPC on `machineID` has settled on the daemon, or the calling task is cancelled.
    public func waitForPendingCloseSizing(machineID: String) async {
        while activeCloseSizing[machineID, default: 0] > 0, !Task.isCancelled {
            nextCloseSizingWaiterID &+= 1
            let waiterID = nextCloseSizingWaiterID
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled || activeCloseSizing[machineID, default: 0] == 0 {
                        continuation.resume()
                    } else {
                        closeSizingWaiters[machineID, default: []].append((waiterID, continuation))
                    }
                }
            } onCancel: {
                // task-owner: ReopenCoordinator.waitForPendingCloseSizing (one-shot waiter cleanup on cancellation)
                Task { @MainActor [weak self] in
                    self?.cancelCloseSizingWaiter(machineID: machineID, id: waiterID)
                }
            }
        }
    }

    private func cancelCloseSizingWaiter(machineID: String, id: UInt64) {
        guard var list = closeSizingWaiters[machineID],
              let index = list.firstIndex(where: { $0.id == id }) else { return }
        let entry = list.remove(at: index)
        if list.isEmpty {
            closeSizingWaiters.removeValue(forKey: machineID)
        } else {
            closeSizingWaiters[machineID] = list
        }
        entry.continuation.resume()
    }
}

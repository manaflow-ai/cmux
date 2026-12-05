import Foundation

extension ReopenCoordinator {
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
            for waiter in waiters { waiter.resume() }
        } else {
            activeCloseSizing[machineID] = remaining
        }
    }

    /// Waits (event-driven) until every currently in-flight close-sizing RPC on `machineID`
    /// has settled on the daemon.
    public func waitForPendingCloseSizing(machineID: String) async {
        while activeCloseSizing[machineID, default: 0] > 0 {
            await withCheckedContinuation { continuation in
                if activeCloseSizing[machineID, default: 0] == 0 {
                    continuation.resume()
                } else {
                    closeSizingWaiters[machineID, default: []].append(continuation)
                }
            }
        }
    }
}

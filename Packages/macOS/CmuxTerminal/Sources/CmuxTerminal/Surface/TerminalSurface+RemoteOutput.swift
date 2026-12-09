public import Foundation
import GhosttyKit

// MARK: - Remote output: the parser lane and the pre-runtime buffer

extension TerminalSurface {
    /// Enqueues remote tmux `%output` for the terminal parser.
    ///
    /// The native parser runs on the surface generation's FIFO output lane and
    /// this method returns without waiting for Ghostty's renderer-state mutex.
    /// If the runtime is not live yet, a bounded tail is buffered and flushed on
    /// creation.
    /// - Returns: false when that buffer had to drop bytes to hold `data`.
    @MainActor
    @discardableResult
    public func processRemoteOutput(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        guard let surface = liveSurfaceForGhosttyAccess(reason: "remoteOutput") else {
            let overflow = data.count > maxPendingRemoteOutputBytes - pendingRemoteOutput.count
            pendingRemoteOutput.append(data)
            if pendingRemoteOutput.count > maxPendingRemoteOutputBytes {
                pendingRemoteOutput.removeFirst(pendingRemoteOutput.count - maxPendingRemoteOutputBytes)
            }
            if overflow { discardPendingRemoteReplayCompletions() }
            return !overflow
        }
        flushPendingRemoteOutput(to: surface)
        remoteOutputLane.enqueue(data, to: surface)
        return true
    }

    @MainActor
    func flushPendingRemoteOutput(to surface: ghostty_surface_t) {
        guard !pendingRemoteOutput.isEmpty else { return }
        let buffered = pendingRemoteOutput
        pendingRemoteOutput = Data()
        let replayCompletions = pendingRemoteReplayCompletions
        pendingRemoteReplayCompletions.removeAll(keepingCapacity: true)
        remoteOutputLane.enqueue(buffered, to: surface) {
            replayCompletions.forEach { $0.applied() }
        }
    }

    @MainActor
    func discardPendingRemoteReplayCompletions() {
        let replayCompletions = pendingRemoteReplayCompletions
        pendingRemoteReplayCompletions.removeAll(keepingCapacity: true)
        replayCompletions.forEach { $0.discarded() }
    }
}

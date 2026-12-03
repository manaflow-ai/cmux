import CmuxNextCloud
import Foundation
import os

// A move's Cloud machine and what a Cancel leaves of it, as Rust's reducer decides (`place::after_cancel`): a machine the
// move made is paused and kept as the chat's Retry, never left running or forgotten; one the person named stays as it was.
extension CloudPlaceFlows {
    /// The move's Cloud machine, once picked or made: `fresh` when the move made it.
    @discardableResult
    public func machine(_ session: String?, id: String, fresh: Bool) -> Next {
        session.map { report($0, ["event": "machine", "id": id, "fresh": fresh]) } ?? .go
    }

    /// Ends a cancelled move's machine as the reducer says: pauses it through `pause` when the move made it, and answers the
    /// machine the chat's Retry resumes (nil: none). Awaited in the move's own work, so nothing outlives it unowned.
    public func endCancelled(_ session: String?, pause: (String) async throws -> Void) async -> String? {
        guard let session, let after = moveView(of: session) as? [String: Any],
              let decided = after["afterCancel"] as? [String: Any] else { return nil }
        if let machineID = decided["pause"] as? String {
            do { try await pause(machineID) } catch {
                Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")
                    .error("cloud move: the cancelled move's machine was not paused: \(String(describing: error), privacy: .public)")
            }
        }
        return decided["retryOn"] as? String
    }
}

import CmuxNextCompat
import Foundation
import os

/// Refused Cloud API calls, logged at most once a minute per call and kind with how many there were since: a caller
/// that retries a refused call in a loop (2026-11-30: `cloud.owner.op` refused thousands of times in minutes, each one
/// then a child process and a temp file) shows in the log by name instead of only as load.
nonisolated final class CloudCallRefusals: Sendable {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")
    private let seen = Mutex<[String: Entry]>([:])

    private struct Entry {
        var logged: ContinuousClock.Instant
        var count: Int
    }

    /// Counts one refusal; logs it when this call and kind logged nothing in the last minute.
    func note(call: String, kind: String?, message: String?) {
        let key = "\(call) \(kind ?? "?")", now = ContinuousClock.now
        let count: Int? = seen.withLock { seen in
            if let entry = seen[key], now - entry.logged < .seconds(60) {
                seen[key]?.count += 1
                return nil
            }
            let since = (seen[key]?.count ?? 0) + 1
            seen[key] = Entry(logged: now, count: 0)
            return since
        }
        guard let count else { return }
        Self.logger.error("cloud.\(call, privacy: .public) refused (\(kind ?? "?", privacy: .public)), \(count, privacy: .public) since the last line: \(String((message ?? "").prefix(200)), privacy: .public)")
    }
}

extension Optional where Wrapped == CloudMachineIO {
    /// `failure`, counted in this machine IO's ``CloudCallRefusals`` first (`error`: the answer's failure object).
    func noting(_ failure: CloudAPIError, of call: String, _ error: Any?) -> CloudAPIError {
        let error = error as? [String: Any]
        self?.refusals.note(call: call, kind: error?["kind"] as? String, message: error?["message"] as? String)
        return failure
    }
}

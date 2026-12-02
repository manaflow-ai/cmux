import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "request-bytes")

/// A debug log of what each acpmux message from the Mac cost: its method (a reply's is the
/// request's), its bytes as read (inflated, for a compressed one), and whether it answered a
/// request or was a notice. The Mac logs the same per channel (cmux-mobile-host
/// `request_bytes.rs`); this side says it from the phone's view, where a reconnect's catch-up
/// can be told from a live stream.
///
/// Off unless `cmuxMobile.debug.requestBytes` is on. On, every message of 64 KiB or more is
/// logged as it arrives, and a per-method total every 30 s while any arrived.
enum RequestBytesLog {
    /// The debug switch; off by default.
    nonisolated static let enabledKey = "cmuxMobile.debug.requestBytes"
    /// A single message this large is logged on its own.
    nonisolated static let bigMessage = 64 * 1024
    /// How often the per-method totals are logged.
    nonisolated static let window: TimeInterval = 30

    private struct Tally {
        var count = 0
        var bytes = 0
    }

    private static let state = Mutex()

    private final class Mutex: @unchecked Sendable {
        let lock = NSLock()
        var tallies: [String: Tally] = [:]
        var windowStart = Date()
        var enabled: Bool?
        var checkedAt = Date.distantPast
    }

    /// Whether the log is on (read from defaults at most once a second).
    nonisolated static var isOn: Bool {
        state.lock.withLock {
            let now = Date()
            if let enabled = state.enabled, now.timeIntervalSince(state.checkedAt) < 1 { return enabled }
            let enabled = UserDefaults.standard.bool(forKey: enabledKey)
            state.enabled = enabled
            state.checkedAt = now
            return enabled
        }
    }

    /// One message of `bytes` for `method`.
    nonisolated static func note(method: String, bytes: Int, reply: Bool) {
        if bytes >= bigMessage {
            log.info("acpmux \(reply ? "reply" : "notice", privacy: .public) \(method, privacy: .public) \(bytes) bytes")
        }
        let flushed: [(String, Tally)]? = state.lock.withLock {
            state.tallies[method, default: Tally()].count += 1
            state.tallies[method, default: Tally()].bytes += bytes
            let now = Date()
            guard now.timeIntervalSince(state.windowStart) >= window else { return nil }
            let rows = state.tallies.sorted { $0.value.bytes > $1.value.bytes }
            state.tallies = [:]
            state.windowStart = now
            return rows
        }
        if let flushed {
            let total = flushed.reduce(0) { $0 + $1.1.bytes }
            let top = flushed.prefix(8).map { "\($0.0)=\($0.1.bytes)/\($0.1.count)" }.joined(separator: " ")
            log.info("acpmux bytes over \(Int(window))s: \(total) total, \(top, privacy: .public)")
        }
    }
}

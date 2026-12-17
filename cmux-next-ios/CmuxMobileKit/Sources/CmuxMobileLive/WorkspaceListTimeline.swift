import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation
import os

/// One read of a Mac's whole workspace list on the session timeline: `list`/`start` (resumed or from the
/// first page), `first_rows` (when rows first showed), one `page` per request (rows, bytes, ms, and whether
/// the Mac had dropped the snapshot), and `done` or `failed` with the totals and workspaces per second.
///
/// The read itself is not slowed: a page's rows are counted off its path (the reply is parsed once more on a
/// utility task), and the totals are said after the read returned.
final class WorkspaceListTimeline: Sendable {
    /// True inside a read that is already observed (the snapshot read falls back to the plain one).
    @TaskLocal static var observing = false

    private struct Totals: Sendable {
        var pages = 0
        var bytes = 0
        var rows = 0
        var restarts = 0
        var saidFirstRows = false
        var counting: [Task<Void, Never>] = []
    }

    private let codes: [String: TimelineWord]
    private let began = ContinuousClock.now
    // lint:allow lock - counters only; the region never suspends.
    private let totals = OSAllocatedUnfairLock(initialState: Totals())

    /// Nil when the timeline is off or this read is inside an observed one: the caller reads as before.
    static func begin(macID: String, resumed: Bool, snapshots: Bool, window: Int) -> WorkspaceListTimeline? {
        guard SessionTimeline.shared.isOn, !observing else { return nil }
        return WorkspaceListTimeline(macID: macID, resumed: resumed, snapshots: snapshots, window: window)
    }

    private init(macID: String, resumed: Bool, snapshots: Bool, window: Int) {
        codes = ["mac": .hash(macID), "state": snapshots ? "snapshot" : "live"]
        SessionTimeline.shared.emit(.list, "start", codes: codes, numbers: ["count": Double(window)], flags: ["resumed": resumed])
    }

    /// `request`, timed and counted.
    func request(_ inner: @escaping @Sendable (Data) async throws -> Data) -> @Sendable (Data) async throws -> Data {
        { [self] asked in
            let sent = ContinuousClock.now
            do {
                let reply = try await inner(asked)
                page(reply, ms: (ContinuousClock.now - sent).timelineMs, asked: asked.count)
                return reply
            } catch {
                var codes = codes
                codes["error_code"] = (error as? LinkError).map { TimelineWord.id($0.code) } ?? (error is CancellationError ? "cancelled" : "other")
                SessionTimeline.shared.emit(.list, "page_failed", codes: codes, numbers: ["ms": (ContinuousClock.now - sent).timelineMs])
                throw error
            }
        }
    }

    /// The first page when it came with the bind's setup write (no request of its own, so no time).
    func bundled(_ reply: Data?) {
        if let reply { page(reply, ms: nil, asked: 0) }
    }

    private func page(_ reply: Data, ms: Double?, asked: Int) {
        let index = totals.withLock { totals -> Int in
            totals.pages += 1
            totals.bytes += reply.count
            return totals.pages
        }
        let codes = codes
        // task-owner: counts one page's rows off the read's path and says the page; ends when done.
        let counting = Task.detached(priority: .utility) { [totals] in
            let counted = Self.counted(reply)
            let rows = counted.rows
            let expired = counted.expired
            totals.withLock { totals in
                // The list's own rows: a catch-up's rows are ones the pages already gave, as they are now.
                if !counted.catchUp { totals.rows += rows }
                if expired { totals.restarts += 1 }
            }
            var codes = codes
            if expired { codes["reason"] = "snapshot_expired" }
            var numbers: [String: Double] = ["page": Double(index), "rows": Double(rows), "bytes": Double(reply.count), "bytes_out": Double(asked)]
            if let ms { numbers["ms"] = ms } else { codes["rule"] = "bundled_with_setup" }
            if counted.catchUp { codes["rule"] = "catch_up" }
            if let total = counted.total { numbers["total_rows"] = Double(total) }
            SessionTimeline.shared.emit(.list, expired ? "restart" : "page", codes: codes, numbers: numbers)
        }
        totals.withLock { $0.counting.append(counting) }
    }

    /// What one reply of the read carried: a page's rows, or the rows a catch-up after the last page
    /// (`since`, a `delta` reply) changed. Those come under `changed`, not `workspaces`: counted as a
    /// page's they read as "0 rows" whatever the reply weighed (254 KB after a daemon restart, 2026-12-11).
    struct Counted: Equatable {
        var rows = 0
        var catchUp = false
        var expired = false
        var total: Int?
    }

    static func counted(_ reply: Data) -> Counted {
        guard let parsed = WorkspaceSync.Page(reply) else { return Counted() }
        if parsed.data["delta"] as? Bool == true {
            return Counted(rows: (parsed.data["changed"] as? [Any])?.count ?? 0, catchUp: true)
        }
        return Counted(rows: parsed.workspaces.count, expired: parsed.snapshotExpired, total: parsed.total)
    }

    /// `firstRows`, saying when rows first showed.
    func firstRows(_ inner: (@Sendable (Data) async -> Void)?) -> (@Sendable (Data) async -> Void)? {
        guard let inner else { return nil }
        return { [self] rows in
            let first = totals.withLock { totals -> Bool in
                defer { totals.saidFirstRows = true }
                return !totals.saidFirstRows
            }
            if first {
                SessionTimeline.shared.emit(.list, "first_rows", codes: codes,
                                            numbers: ["ms": (ContinuousClock.now - began).timelineMs, "bytes": Double(rows.count)])
            }
            await inner(rows)
        }
    }

    /// The read ended: the totals, once every page is counted.
    func ended(_ error: (any Error)?) {
        let ms = (ContinuousClock.now - began).timelineMs
        let counting = totals.withLock { $0.counting }
        var codes = codes
        if let error {
            codes["error_code"] = (error as? LinkError).map { TimelineWord.id($0.code) } ?? (error is CancellationError ? "cancelled" : "other")
        }
        let name: TimelineWord = error == nil ? "done" : "failed"
        // task-owner: waits for the page counts, says the totals; ends when done.
        Task.detached(priority: .utility) { [totals, codes] in
            for task in counting { await task.value }
            let read = totals.withLock { $0 }
            var numbers: [String: Double] = ["ms": ms, "pages": Double(read.pages), "bytes": Double(read.bytes),
                                             "total_rows": Double(read.rows), "count": Double(read.restarts)]
            if ms > 0 { numbers["rows_per_s"] = (Double(read.rows) / (ms / 1000) * 10).rounded() / 10 }
            SessionTimeline.shared.emit(.list, name, codes: codes, numbers: numbers, flags: ["ok": error == nil])
        }
    }
}

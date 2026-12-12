import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation
import os

/// The Workspaces list after its first whole read: what changed past the place the phone holds
/// (`list-workspaces {since, limit}`, `workspace-list-delta-v1`), not the whole list again.
///
/// Before, a list on a live channel sent `known` and was answered `unchanged` or the whole tree,
/// and a new channel's first list sent nothing and read the whole tree. On a busy Mac the tree's
/// revision has always moved, so every list was whole: on 2026-12-11 a phone read 1,500 workspaces
/// (2.7 MB, 10 s at the median over a relay) 40 times in 44 foreground minutes, 34 of them on a
/// channel that never dropped (17 after a notification, 10 after an arrangement change, 7 others)
/// and 6 at a new channel. The delta the daemon keeps for a snapshot's pages answered none of them:
/// it was asked only as the catch-up after the last page.
///
/// Now the tree a whole read ends in keeps the catch-up's cursor (`WorkspaceProjection.cursor`), a
/// list asks from it first, and the reply's rows are merged into the rows held
/// (`WorkspaceProjection.caughtUp`). The whole list is read only when the Mac cannot answer the
/// cursor (`since_stale`: another daemon run, a cursor older than its ring, a catch-up past 2 MiB)
/// or the rows do not add up to the Mac's.
extension WorkspaceSync {
    /// Each Mac's cursor as its sync holds it, read where a setup is written before the main actor
    /// is reached (`prepare`, right after the dial): by Mac id, for this run of the app.
    // lint:allow lock - a dictionary read or write; no I/O inside.
    private nonisolated static let cursors = OSAllocatedUnfairLock(initialState: [String: WorkspaceProjection.ListCursor]())

    /// The cursor `macID`'s list holds now, if its rows can take a catch-up.
    nonisolated static func heldCursor(_ macID: String) -> WorkspaceProjection.ListCursor? {
        cursors.withLock { $0[macID] }
    }

    nonisolated static func noteCursor(_ cursor: WorkspaceProjection.ListCursor?, macID: String) {
        guard !macID.isEmpty else { return }
        cursors.withLock { $0[macID] = cursor }
    }

    /// Forgets every Mac's cursor (sign-out, tests).
    nonisolated static func forgetAllCursors() {
        cursors.withLock { $0.removeAll() }
    }

    /// Asks `client` what changed past `projection`'s cursor and merges it. `.stale` when there is
    /// no cursor or the answer cannot be merged: the caller reads the list whole.
    func catchUp(_ client: DaemonClient, _ projection: WorkspaceProjection) async throws -> WorkspaceProjection.CaughtUp {
        guard let cursor = await projection.cursor else { return .stale }
        let mac: String = macID
        let asked = ContinuousClock.now
        let params: [String: Any] = ["since": cursor.params, "limit": Self.wholeListPageLimit]
        let line: DaemonClient.ReceivedLine = try await client.requestReceiving("list-workspaces", params: params)
        let caught = await Self.merged(line.data, from: cursor, into: projection, macID: mac, ms: Self.milliseconds(since: asked),
                                       at: "refresh")
        return caught
    }

    /// `reply` (a catch-up asked from `asked`) merged into its rows, said in the log and on
    /// the session timeline (`list`/`delta`: `state` is `unchanged`, `merged` or `stale`). A stale
    /// one forgets the cursor, so the list after it is not asked the same way again.
    nonisolated static func merged(_ reply: Data, from asked: WorkspaceProjection.ListCursor, into projection: WorkspaceProjection,
                                   macID: String, ms: Int, at point: TimelineWord,
                                   always: Bool = false) async -> WorkspaceProjection.CaughtUp {
        let caught = await projection.caughtUp(with: reply, from: asked, always: always)
        let state: TimelineWord
        var rows = 0
        switch caught {
        case .unchanged: state = "unchanged"
        case .whole(_, let changed):
            state = "merged"
            rows = changed
        case .stale:
            state = "stale"
            await projection.forgetCursor()
            noteCursor(nil, macID: macID)
        }
        listLog.notice("workspaces list: catch-up \(state.value, privacy: .public) at=\(point.value, privacy: .public) ms=\(ms, privacy: .public) bytes=\(reply.count, privacy: .public) rows=\(rows, privacy: .public)")
        SessionTimeline.shared.emit(.list, "delta", codes: ["mac": .hash(macID), "state": state, "rule": point],
                                    numbers: ["ms": Double(ms), "bytes": Double(reply.count), "rows": Double(rows)])
        return caught
    }
}

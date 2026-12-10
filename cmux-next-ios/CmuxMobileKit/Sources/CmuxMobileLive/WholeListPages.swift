import Foundation

/// The whole `list-workspaces` tree read as pages (`list-workspaces-page-v1`), never as one reply.
///
/// A Mac's whole tree is one JSON line: 1.3 MB at 295 workspaces (2026-12-02), about 18–60 s over a
/// TURN relay at 20–75 KB/s. The phone's 15 s reply deadline cut it every time, it asked again
/// with the link still full of the last answer, and the Workspaces list never got past the first
/// window: 9 rows, every one pinned, as the daemon bounds a page at 64 KiB of rows. Read as
/// pages, each answer is at most 64 KiB plus one row, and the link carries the phone's other
/// requests (a terminal's attach) between them instead of behind one long line.
///
/// A page carries no `tree_revision` (a part of the tree is not a tree to hold). A daemon that
/// says which revision each page was read at (`page_tree_revision`) lets the joined tree hold it
/// when every page agrees, so the next list is answered `unchanged`; without it the joined tree
/// has none, and the next list after it sends `known: {}` and reads the tree again.
extension WorkspaceSync {
    /// Where a paged read stopped: the pages read so far, kept so a read the link cut (a stalled relay,
    /// a lost channel) goes on from the next page on a new channel instead of from the first. A long
    /// list over TURN is 110 pages at about 2 s each: starting over at each stall never finished it
    /// (the real-link rig, 2026-12-08).
    ///
    /// It holds only while the Mac's registry and generation are the ones the pages were read at (a
    /// new read's first page says them); otherwise the read starts over.
    struct WholeListResume: @unchecked Sendable {
        var macID: String
        /// The first page's reply (the joined tree's shape).
        var start: Data
        var rows: [[String: Any]]
        /// The last page read: its `next` is where the read goes on.
        var last: Data
        var count: Int
        var revision: String?
        /// When it was kept: one older than ``WorkspaceSync/listResumeAge`` is not gone on from.
        var savedAt = Date()

        var registryID: String? { Page(start)?.registryID }
        var generation: String? { Page(start)?.generation }
        /// The next page's position.
        var next: Int? { Page(last)?.next }
    }

    /// The rows a page asks for: the daemon's 64 KiB bound ends each page first.
    nonisolated static let wholeListPageLimit = 100_000
    /// Reads again from the first page when the workspaces changed while the pages were read
    /// (a page past a moved row may repeat or skip one), at most this many times.
    nonisolated static let wholeListAttempts = 3
    /// A read of more pages than this is not started again when the workspaces changed under
    /// it. Reading again is cheap for a short list and likely to find it still. A long list on
    /// a busy Mac changes during every read of it: 10,000 workspaces took 16 s to read, changed
    /// each time, and were read three times over before the list went live (48 s; 2026-12-05).
    /// The pages of such a read are joined as they came, with the rows around each change read
    /// again (`wholeListBridgeRows`), and the changes themselves reach the caller as the events
    /// it received while the pages were read (`WorkspaceSync` replays them over the joined tree).
    nonisolated static let wholeListRestartPages = 16
    /// When the workspaces changed between two pages, the rows just before the place the pages
    /// meet are read again, at least this many: a workspace that closed (or moved away) among
    /// the pages read pulls the next rows back across that place, where no page would read them.
    nonisolated static let wholeListBridgeRows = 8
    /// A runaway bound: a tree of 64 KiB pages this many long is past any real Mac.
    nonisolated static let wholeListMaxPages = 4096

    /// `list-workspaces` with `params` (a JSON object's bytes) as one tree. Without `pages`, the one
    /// request as before.
    /// With them: the first page (with `params`' `known`, so a current tree still answers
    /// `unchanged` in O(1)), then each page from its `next`, joined into the whole reply's shape
    /// with no `total`, `next` or `tree_revision`. An error, `unchanged` or a whole-tree answer
    /// comes back as the daemon sent it.
    ///
    /// `firstRows` gets the pages read so far, joined the same way, while the rest are read: after
    /// the first page, then each time the pages read have doubled (1, 2, 4, 8, ...), so a tree of
    /// any length is shown a handful of times and its rows are joined about twice in all. It never
    /// gets fewer rows than it got before (a read that starts again shows nothing until it is
    /// past what was shown), and never the last page: the whole tree is the return value.
    ///
    /// `first` is the first page's reply when the caller holds it already (a setup that asked for
    /// it, `prepare`): it is not asked again, unless the read starts again.
    ///
    /// `resume` is where an earlier read of the same Mac stopped: the read goes on from its next page
    /// when the first page asked now (or `first`) names the same registry and generation, and starts
    /// over otherwise. `saved` gets where the read is after each page (nil once it is whole), for the
    /// next read to go on from.
    nonisolated static func wholeList(params: Data, pages: Bool, first held: Data? = nil,
                                      resume: WholeListResume? = nil, macID: String = "",
                                      saved: (@Sendable (WholeListResume?) async -> Void)? = nil,
                                      firstRows: (@Sendable (Data) async -> Void)? = nil,
                                      request: @Sendable (Data) async throws -> Data) async throws -> Data {
        guard pages else { return try await request(params) }
        var resume = resume?.macID == macID ? resume : nil
        var shown = 0
        var fields = (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]
        fields["limit"] = wholeListPageLimit
        let first = try JSONSerialization.data(withJSONObject: fields)
        var attempt = 0
        while true {
            attempt += 1
            let reply: Data
            if attempt == 1, let held { reply = held } else { reply = try await request(first) }
            guard var start = Page(reply), start.next != nil else {
                await saved?(nil)
                return reply
            }
            var rows = start.workspaces
            // The revision every page so far was read at; nil once one page says another, or none.
            var revision = start.pageTreeRevision
            var last = start
            var position = 0
            var count = 1
            var showAt = 1
            // Goes on where an earlier read of this Mac stopped, when the Mac's list is still the one
            // it read (same registry and generation).
            let heldResume = resume
            resume = nil
            if let held = heldResume, let heldStart = Page(held.start), let heldLast = Page(held.last),
               heldStart.registryID == start.registryID, heldStart.generation == start.generation,
               held.count > 1, heldLast.next != nil {
                // The pages read before the cut were read on another channel, whose events (the changes
                // made meanwhile) went with it: the joined tree holds no revision, so the next list
                // reads it again, while this one is shown.
                start = heldStart
                rows = held.rows
                revision = nil
                last = heldLast
                count = held.count
                position = 0
            }
            if let firstRows, rows.count > shown {
                shown = rows.count
                showAt = 2
                await firstRows(start.joined(rows))
            }
            while let next = last.next {
                guard next > position, count < wholeListMaxPages else {
                    throw DaemonReplyError(message: "list-workspaces pages did not advance", code: nil)
                }
                position = next
                let reply = try await request(JSONSerialization.data(withJSONObject: ["limit": wholeListPageLimit, "after": next]))
                guard let page = Page(reply) else {
                    // An error line throws as the daemon's; anything else is not a page.
                    try check(reply)
                    throw DaemonReplyError(message: "list-workspaces page is not a page", code: nil)
                }
                if let before = last.workspaceRevision, let now = page.workspaceRevision, now != before {
                    // Each change moves a row by one place at most (a group's move, by its rows).
                    let reach = min(next, max(wholeListBridgeRows, abs(now - before) * 2))
                    let bridge = try await request(JSONSerialization.data(withJSONObject: ["limit": reach, "after": next - reach]))
                    // Before this page's rows, where they are in the Mac's order; rows read already stay where they were (`joined`).
                    if let bridge = Page(bridge) { rows += bridge.workspaces }
                }
                rows += page.workspaces
                if page.pageTreeRevision != revision { revision = nil }
                last = page
                count += 1
                if let saved, page.next != nil {
                    await saved(WholeListResume(macID: macID, start: start.raw, rows: rows, last: page.raw,
                                                count: count, revision: revision))
                }
                if let firstRows, page.next != nil, count >= showAt, rows.count > shown {
                    shown = rows.count
                    showAt = count * 2
                    await firstRows(start.joined(rows))
                }
            }
            let replaced = last.registryID != start.registryID || last.generation != start.generation
            if replaced || (last.workspaceRevision != start.workspaceRevision && count <= wholeListRestartPages) {
                guard attempt >= wholeListAttempts else { continue }
            }
            // The daemon reads the revision before it reads a page's rows: pages that all name one
            // revision were read with nothing changing between them, and a change that landed under
            // the last page moved the daemon's revision past the one held, so the next list reads again.
            await saved?(nil)
            return start.joined(rows, treeRevision: revision)
        }
    }

    /// One `list-workspaces` page's reply.
    struct Page {
        var object: [String: Any]
        var data: [String: Any]
        var wrapped: Bool
        var workspaces: [[String: Any]]
        var next: Int?
        var registryID: String?
        var generation: String?
        var workspaceRevision: Int?
        /// The daemon's tree revision when it read this page (a daemon that says it).
        var pageTreeRevision: String?

        /// The reply as it came.
        var raw: Data

        /// Nil for an error line, `unchanged`, or a reply with no `workspaces`.
        init?(_ reply: Data) {
            raw = reply
            guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
                  object["ok"] as? Bool != false else { return nil }
            let data = object["data"] as? [String: Any]
            let fields = data ?? object
            guard fields["unchanged"] as? Bool != true, let workspaces = fields["workspaces"] as? [[String: Any]] else { return nil }
            self.object = object
            self.data = fields
            wrapped = data != nil
            self.workspaces = workspaces
            next = fields["next"] as? Int
            registryID = fields["registry_id"] as? String
            generation = fields["generation"] as? String
            workspaceRevision = fields["workspace_revision"] as? Int
            pageTreeRevision = fields["page_tree_revision"] as? String
        }

        /// This page's reply holding `rows`, each workspace once (by `key`, else `id`), as a whole
        /// tree: with `treeRevision` when the pages were all read at it, else with none.
        func joined(_ rows: [[String: Any]], treeRevision: String? = nil) -> Data {
            var seen: Set<String> = []
            var unique: [[String: Any]] = []
            unique.reserveCapacity(rows.count)
            for row in rows {
                let id = (row["key"] as? String) ?? (row["id"] as? Int).map { "#\($0)" }
                if let id, !seen.insert(id).inserted { continue }
                unique.append(row)
            }
            var fields = data
            fields["workspaces"] = unique
            for key in ["next", "total", "tree_revision", "page_tree_revision"] { fields.removeValue(forKey: key) }
            if let treeRevision { fields["tree_revision"] = treeRevision }
            var whole = object
            if wrapped { whole["data"] = fields } else { whole = fields }
            return (try? JSONSerialization.data(withJSONObject: whole)) ?? Data()
        }
    }
}

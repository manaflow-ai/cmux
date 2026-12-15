import Foundation
import OSLog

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
        /// The snapshot the pages were cut from (`list-workspaces-snapshot-v1`); nil for pages read
        /// from the Mac's live list. The Mac holds a snapshot by its id for a while after its last
        /// page, whichever channel asks: the read goes on from `last`'s `next` with no first page
        /// asked again, and starts over only when the Mac says the snapshot is gone.
        var snapshot: String?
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
    ///
    /// With `snapshots` (a daemon that lists ``WorkspaceSync/snapshotCapability``) the pages are read
    /// from one copy of the Mac's tree instead (``snapshotList(params:first:resume:macID:saved:firstRows:request:)``),
    /// and `resume` is gone on from only when it is a snapshot's.
    ///
    /// With `sizer` (a daemon that lists ``WorkspaceSync/pageBytesCapability``) a snapshot's pages
    /// after the first ask for `page_bytes`, sized to the link (``ListPageSizer``); `request`'s
    /// caller tells the sizer of each reply. Without one, every request is as before.
    nonisolated static func wholeList(params: Data, pages: Bool, snapshots: Bool = false, first held: Data? = nil,
                                      resume: WholeListResume? = nil, macID: String = "", window: Int = 1,
                                      catchUpLater: Bool = false, sizer: ListPageSizer? = nil,
                                      saved: (@Sendable (WholeListResume?) async -> Void)? = nil,
                                      firstRows: (@Sendable (Data) async -> Void)? = nil,
                                      request: @escaping @Sendable (Data) async throws -> Data) async throws -> Data {
        // The session timeline (manaflow.ai accounts): the same read, with each request timed.
        guard let timeline = WorkspaceListTimeline.begin(macID: macID, resumed: resume != nil, snapshots: snapshots, window: window) else {
            return try await readWholeList(params: params, pages: pages, snapshots: snapshots, first: held, resume: resume, macID: macID,
                                           window: window, catchUpLater: catchUpLater, sizer: sizer, saved: saved, firstRows: firstRows,
                                           request: request)
        }
        timeline.bundled(held)
        do {
            let whole = try await WorkspaceListTimeline.$observing.withValue(true) {
                try await readWholeList(params: params, pages: pages, snapshots: snapshots, first: held, resume: resume, macID: macID,
                                        window: window, catchUpLater: catchUpLater, sizer: sizer, saved: saved,
                                        firstRows: timeline.firstRows(firstRows), request: timeline.request(request))
            }
            timeline.ended(nil)
            return whole
        } catch {
            timeline.ended(error)
            throw error
        }
    }

    /// ``wholeList(params:pages:snapshots:first:resume:macID:window:saved:firstRows:request:)``'s read.
    nonisolated static func readWholeList(params: Data, pages: Bool, snapshots: Bool, first held: Data?,
                                          resume: WholeListResume?, macID: String, window: Int,
                                          catchUpLater: Bool = false, sizer: ListPageSizer? = nil,
                                          saved: (@Sendable (WholeListResume?) async -> Void)?,
                                          firstRows: (@Sendable (Data) async -> Void)?,
                                          request: @escaping @Sendable (Data) async throws -> Data) async throws -> Data {
        guard pages else {
            // A Mac that makes snapshots answers a whole tree past the frame cap `too_large`
            // (`cap_whole_list_reply`, only to a phone that declared the capability): read it as pages.
            let reply = try await request(params)
            guard snapshots, isTooLarge(reply) else { return reply }
            return try await snapshotList(params: params, first: nil, resume: resume, macID: macID, window: window,
                                          catchUpLater: catchUpLater, sizer: sizer, saved: saved, firstRows: firstRows, request: request)
        }
        if snapshots {
            return try await snapshotList(params: params, first: held, resume: resume, macID: macID, window: window,
                                          catchUpLater: catchUpLater, sizer: sizer, saved: saved, firstRows: firstRows, request: request)
        }
        // Pages of a snapshot are not pages of the live list: such a read starts over here.
        var resume = resume?.macID == macID && resume?.snapshot == nil ? resume : nil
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

    /// The whole tree read as the pages of one snapshot (`list-workspaces-snapshot-v1`): the first
    /// page asks for `snapshot: true`, and each page after it names the snapshot the daemon made then.
    /// Every page is cut from that one copy of the Mac's tree, so a workspace added, closed or moved
    /// between two pages is neither skipped nor read twice, and no rows are read again around the
    /// place two pages meet (`wholeListBridgeRows`) nor the read started over for a change.
    ///
    /// The changes made while the pages were read come after them, as one catch-up from the cursor
    /// the first page gave (`since: {epoch, seq}`), merged into the joined tree (``mergeCatchUp(joined:catchUp:snapshotRevision:)``).
    /// With `catchUpLater` (a bind's read, which a refresh follows at once) the read ends at its last
    /// page instead, and the joined tree keeps that cursor for the refresh's catch-up.
    ///
    /// A daemon keeps a snapshot for a short while after its last page: a page it no longer holds
    /// (`snapshot_expired`) starts the read again from a new snapshot, at most `wholeListAttempts`
    /// times in all.
    ///
    /// The daemon names a snapshot by its id, whichever connection asks. So the pages can be read on
    /// a channel of their own (`WorkspaceListLane`), and a read the link cut (a stalled relay, a lost
    /// channel, a network change) goes on from its next page on the next channel: `saved` gets where
    /// the read is after each page, and `resume` (an earlier read of the same Mac that stopped in a
    /// snapshot) is gone on from without asking the first page again, its rows shown at once
    /// (`firstRows`). Before, a snapshot belonged to its connection and every new channel started at
    /// the first page: over a link that dropped every 30 s, a list of 45 pages never finished.
    ///
    /// With `window` over 1, the pages after the snapshot's first are asked for several at once
    /// (``snapshotPages(_:saved:firstRows:request:)``).
    /// A resumed snapshot the Mac no longer holds starts the read over, once, like any expired one.
    ///
    /// `first` is used only when it is a snapshot's first page, a whole tree, `unchanged` or an error:
    /// a page with `next` read without a snapshot (a setup sends its first page before the Mac says
    /// what it serves) is not one this read can go on from, and the first page is asked again.
    ///
    /// With `sizer`, each page after the first asks for the `page_bytes` it says then
    /// (``ListPageSizer``), and for as many more rows; the first page never does.
    nonisolated static func snapshotList(params: Data, first held: Data?,
                                         resume: WholeListResume? = nil, macID: String = "", window: Int = 1,
                                         catchUpLater: Bool = false, sizer: ListPageSizer? = nil,
                                         saved: (@Sendable (WholeListResume?) async -> Void)?,
                                         firstRows: (@Sendable (Data) async -> Void)?,
                                         request: @escaping @Sendable (Data) async throws -> Data) async throws -> Data {
        // Where an earlier read of this Mac stopped in a snapshot, with pages still to read.
        var resume: WholeListResume? = resume
        if let kept = resume {
            let goesOn: Bool = kept.macID == macID && kept.snapshot != nil && kept.next != nil && Page(kept.start) != nil
            if !goesOn { resume = nil }
        }
        if resume == nil { await saved?(nil) }
        var usable: Data? = held
        if let held, let heldPage = Page(held), heldPage.next != nil, heldPage.snapshot == nil { usable = nil }
        if let held, isTooLarge(held) { usable = nil }
        var shown = 0
        var fields = (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]
        fields["limit"] = wholeListPageLimit
        fields["snapshot"] = true
        let first = try JSONSerialization.data(withJSONObject: fields)
        var attempt = 0
        while true {
            attempt += 1
            let start: Page
            let snapshot: String
            var rows: [[String: Any]]
            var last: Page
            var count = 1
            let kept: WholeListResume? = resume
            resume = nil
            if let kept, let keptStart = Page(kept.start), let keptLast = Page(kept.last), let id = kept.snapshot {
                // Goes on from the page the earlier read stopped at: no first page is asked again.
                start = keptStart
                snapshot = id
                rows = kept.rows
                last = keptLast
                count = kept.count
                WorkspaceSync.listLog.notice("workspaces list: goes on from snapshot page \(kept.count, privacy: .public) rows=\(kept.rows.count, privacy: .public)")
            } else {
                let reply: Data
                if attempt == 1, let usable { reply = usable } else { reply = try await request(first) }
                guard let asked = Page(reply), asked.next != nil else {
                    await saved?(nil)
                    return reply
                }
                guard let id = asked.snapshot else {
                    // A daemon that listed snapshots but made none: its pages are read as before, from this one.
                    var plain = fields
                    plain.removeValue(forKey: "snapshot")
                    let plainParams: Data = try JSONSerialization.data(withJSONObject: plain)
                    return try await wholeList(params: plainParams, pages: true, first: reply, firstRows: firstRows, request: request)
                }
                start = asked
                snapshot = id
                rows = asked.workspaces
                last = asked
            }
            var position = 0
            var showAt = 1
            var expired = false
            if let firstRows, rows.count > shown {
                shown = rows.count
                showAt = 2
                await firstRows(start.joined(rows))
            }
            // Several pages on their way at once, when the snapshot's first page says how many rows
            // there are and how many a page holds (``snapshotPages(...)``).
            let perPage: Int = start.workspaces.count
            if window > 1, let total = start.total, let from = last.next, perPage > 0, from < total {
                let read = SnapshotRead(macID: macID, snapshot: snapshot, start: start, from: from, total: total,
                                        rowsPerRequest: max(1, perPage * 3 / 4), window: window, rows: rows,
                                        count: count, shown: shown, showAt: showAt, sizer: sizer)
                let ended: SnapshotRead.Ended = try await snapshotPages(read, saved: saved, firstRows: firstRows, request: request)
                rows = ended.rows
                count = ended.count
                shown = ended.shown
                expired = ended.expired
                // Nothing is left for the loop below: every row is in, or the read starts over.
                last = start
                last.next = nil
            }
            while let next = last.next {
                guard next > position, count < wholeListMaxPages else {
                    throw DaemonReplyError(message: "list-workspaces pages did not advance", code: nil)
                }
                position = next
                var asked: [String: Any] = ["limit": wholeListPageLimit, "after": next, "snapshot": snapshot]
                if let bytes = sizer?.pageBytes(window: 1) { asked["page_bytes"] = bytes }
                let reply = try await request(JSONSerialization.data(withJSONObject: asked))
                guard let page = Page(reply) else {
                    // An error line throws as the daemon's; anything else is not a page.
                    try check(reply)
                    throw DaemonReplyError(message: "list-workspaces page is not a page", code: nil)
                }
                // A snapshot the daemon dropped (idle, or another read made a new one) has no more pages.
                if page.snapshotExpired || (page.snapshot != nil && page.snapshot != snapshot) {
                    expired = true
                    break
                }
                rows += page.workspaces
                last = page
                count += 1
                if let saved, page.next != nil {
                    await saved(WholeListResume(macID: macID, start: start.raw, rows: rows, last: page.raw,
                                                count: count, revision: nil, snapshot: snapshot))
                }
                if let firstRows, page.next != nil, count >= showAt, rows.count > shown {
                    shown = rows.count
                    showAt = count * 2
                    await firstRows(start.joined(rows))
                }
            }
            if expired {
                await saved?(nil)
                WorkspaceSync.listLog.notice("workspaces list: the Mac no longer holds the snapshot at page \(count, privacy: .public); reading again from the first page (resumed=\(kept != nil, privacy: .public))")
                guard attempt < wholeListAttempts else {
                    throw DaemonReplyError(message: "list-workspaces snapshot expired", code: nil)
                }
                continue
            }
            await saved?(nil)
            // The tree as it was when the snapshot was made: it holds no revision until the
            // catch-up says nothing changed since.
            let joined: Data = start.joined(rows)
            guard let epoch = start.epoch, let seq = start.seq else { return joined }
            // A bind's read ends here: the tree keeps the place the snapshot's first page gave, and the
            // refresh that follows the bind asks what changed past it (`WorkspaceSync.catchUp`). Asked
            // here, a large catch-up held every row back: after the Mac's daemon restarted, 254 KB of
            // rows that changed while it restored them took 18 to 46 s on the bound channel, after 7 s
            // of pages (2026-12-13).
            if catchUpLater { return start.joined(rows, place: (epoch, seq)) }
            let since: [String: Any] = ["epoch": epoch, "seq": seq]
            let asked: [String: Any] = ["since": since, "limit": wholeListPageLimit]
            let catchUpParams: Data = try JSONSerialization.data(withJSONObject: asked)
            // A catch-up that fails leaves the joined tree as read, with no revision: the next list reads it again.
            let catchUp: Data? = try? await request(catchUpParams)
            guard let catchUp else { return joined }
            return mergeCatchUp(joined: joined, catchUp: catchUp, snapshotRevision: start.pageTreeRevision)
        }
    }

    /// What ``snapshotPages(_:saved:firstRows:request:)`` reads: the rows of `snapshot` from `from`
    /// to `total`, after the pages read so far (`rows`, `count`).
    struct SnapshotRead: @unchecked Sendable {
        var macID: String
        var snapshot: String
        var start: Page
        var from: Int
        var total: Int
        /// The rows each request asks for.
        var rowsPerRequest: Int
        /// How many requests are on their way at once.
        var window: Int
        var rows: [[String: Any]]
        var count: Int
        var shown: Int
        var showAt: Int
        /// Sizes each request to the link (``ListPageSizer``); nil: every request asks `rowsPerRequest`.
        var sizer: ListPageSizer?

        struct Ended: @unchecked Sendable {
            var rows: [[String: Any]]
            var count: Int
            var shown: Int
            /// The Mac no longer holds the snapshot: the read starts over.
            var expired: Bool
        }
    }

    /// The rest of a snapshot's rows, read with several requests on their way at once.
    ///
    /// Read one page after another, each page waits a round trip for the one before it to say where
    /// it ended (`next`): 45 pages over a 300 ms relay spent 14 of their 24 s waiting, with the link
    /// idle between them. A snapshot does not change, so a page can be asked for by its rows
    /// (`after`, `limit`) before the page ahead of it is in: the first page says how many rows there
    /// are (`total`) and how many a page of 64 KiB holds, the rest is cut into requests of three
    /// quarters of that, `window` of them on their way at once, and the Mac answers them in order
    /// with no gap between the replies. A request the Mac's byte bound cut short is followed by one
    /// for the rows it left out.
    ///
    /// With a sizer (``ListPageSizer``) a request is cut when it is sent, not before the read: it
    /// asks for the `page_bytes` the sizer says then and for as many more rows, so the requests
    /// grow as the replies show what the link carries, and there are fewer of them.
    ///
    /// The rows are joined in the Mac's order as they arrive: `saved` gets where the joined rows end
    /// after each page (a read that is cut goes on from there), and `firstRows` the rows so far, as
    /// before.
    nonisolated static func snapshotPages(_ read: SnapshotRead, saved: (@Sendable (WholeListResume?) async -> Void)?,
                                          firstRows: (@Sendable (Data) async -> Void)?,
                                          request: @escaping @Sendable (Data) async throws -> Data) async throws -> SnapshotRead.Ended {
        struct Arrived: @unchecked Sendable {
            var after: Int
            var limit: Int
            var reply: Data
        }
        var rows: [[String: Any]] = read.rows
        var count: Int = read.count
        var shown: Int = read.shown
        var showAt: Int = read.showAt
        var expired = false
        // The rows no request has asked for yet start at `unasked`; `again` holds the rows a request
        // was cut short of, asked for before any new ones. `early`: the pages that came before the
        // page ahead of them.
        var unasked: Int = read.from
        var again: [(after: Int, limit: Int)] = []
        var early: [Int: Page] = [:]
        var position: Int = read.from
        var asked = 0
        let snapshot: String = read.snapshot
        try await withThrowingTaskGroup(of: Arrived.self) { group in
            var onTheirWay = 0
            while true {
                while onTheirWay < read.window {
                    let next: (after: Int, limit: Int, pageBytes: Int?)
                    // What the link carries now: nil, the page as it was.
                    let pageBytes: Int? = read.sizer?.pageBytes(window: read.window)
                    if let cut = again.popLast() {
                        next = (after: cut.after, limit: cut.limit, pageBytes: pageBytes)
                    } else if unasked < read.total {
                        let rows: Int = ListPageSizer.rows(read.rowsPerRequest, pageBytes: pageBytes)
                        next = (after: unasked, limit: min(rows, read.total - unasked), pageBytes: pageBytes)
                        unasked += next.limit
                    } else {
                        break
                    }
                    asked += 1
                    guard asked < wholeListMaxPages * 2 else {
                        throw DaemonReplyError(message: "list-workspaces pages did not advance", code: nil)
                    }
                    onTheirWay += 1
                    group.addTask {
                        var fields: [String: Any] = ["limit": next.limit, "after": next.after, "snapshot": snapshot]
                        if let pageBytes = next.pageBytes { fields["page_bytes"] = pageBytes }
                        let reply: Data = try await request(JSONSerialization.data(withJSONObject: fields))
                        return Arrived(after: next.after, limit: next.limit, reply: reply)
                    }
                }
                guard let arrived = try await group.next() else { break }
                onTheirWay -= 1
                guard let page = Page(arrived.reply) else {
                    // An error line throws as the daemon's; anything else is not a page.
                    try check(arrived.reply)
                    throw DaemonReplyError(message: "list-workspaces page is not a page", code: nil)
                }
                if page.snapshotExpired || (page.snapshot != nil && page.snapshot != snapshot) {
                    expired = true
                    group.cancelAll()
                    break
                }
                let got: Int = page.workspaces.count
                guard got > 0 else {
                    throw DaemonReplyError(message: "list-workspaces pages did not advance", code: nil)
                }
                // The Mac's byte bound ended the page before the rows asked for: the rest is asked next.
                if got < arrived.limit {
                    again.append((after: arrived.after + got, limit: arrived.limit - got))
                }
                early[arrived.after] = page
                while let page = early.removeValue(forKey: position) {
                    rows += page.workspaces
                    position += page.workspaces.count
                    count += 1
                    let more: Bool = position < read.total
                    if let saved, more {
                        await saved(WholeListResume(macID: read.macID, start: read.start.raw, rows: rows, last: page.raw,
                                                    count: count, revision: nil, snapshot: snapshot))
                    }
                    if let firstRows, more, count >= showAt, rows.count > shown {
                        shown = rows.count
                        showAt = count * 2
                        await firstRows(read.start.joined(rows))
                    }
                }
            }
        }
        if !expired, position < read.total {
            throw DaemonReplyError(message: "list-workspaces pages did not advance", code: nil)
        }
        return SnapshotRead.Ended(rows: rows, count: count, shown: shown, expired: expired)
    }

    /// `joined` (a whole tree read from one snapshot, with no `tree_revision`) with the catch-up
    /// `list-workspaces {since}` answered after its last page.
    ///
    /// A `delta` reply replaces each `changed` row by its `id` where it is (a new one goes last),
    /// drops the `removed` ids, orders the rows by `order` when it says one (rows it does not name
    /// keep their order after it), takes its `groups` when it has them, and takes its revisions,
    /// registry and generation. The tree holds the snapshot's revision (`snapshotRevision`) only
    /// when the catch-up changed nothing: then the tree is the one the daemon holds at that revision.
    /// It also takes the delta's cursor (`epoch`, `seq`): the place the next catch-up starts from.
    /// Anything else (`since_stale`, an error, a reply that is not one) leaves `joined` as it is,
    /// with no cursor.
    nonisolated static func mergeCatchUp(joined: Data, catchUp: Data, snapshotRevision: String?) -> Data {
        guard var whole = (try? JSONSerialization.jsonObject(with: joined)) as? [String: Any] else { return joined }
        guard let reply = (try? JSONSerialization.jsonObject(with: catchUp)) as? [String: Any],
              reply["ok"] as? Bool != false else { return joined }
        let delta: [String: Any] = reply["data"] as? [String: Any] ?? reply
        guard delta["delta"] as? Bool == true else { return joined }
        let wrapped: [String: Any]? = whole["data"] as? [String: Any]
        var fields: [String: Any] = wrapped ?? whole
        mergeDelta(delta, into: &fields, snapshotRevision: snapshotRevision)
        if wrapped != nil { whole["data"] = fields } else { whole = fields }
        return (try? JSONSerialization.data(withJSONObject: whole)) ?? joined
    }

    /// ``mergeCatchUp(joined:catchUp:snapshotRevision:)`` on a tree's fields (`workspaces`, `groups`,
    /// the revisions) and a `delta` reply's: what `WorkspaceProjection` merges into the rows it holds.
    nonisolated static func mergeDelta(_ delta: [String: Any], into fields: inout [String: Any], snapshotRevision: String?) {
        var rows: [[String: Any]] = fields["workspaces"] as? [[String: Any]] ?? []
        let changed: [[String: Any]] = delta["changed"] as? [[String: Any]] ?? []
        let removed: [Int] = delta["removed"] as? [Int] ?? []
        let order: [Int]? = delta["order"] as? [Int]
        var groups: Any? = delta["groups"]
        if groups is NSNull { groups = nil }

        var index: [Int: Int] = [:]
        for (at, row) in rows.enumerated() {
            if let id = row["id"] as? Int { index[id] = at }
        }
        for row in changed {
            guard let id = row["id"] as? Int else { continue }
            if let at = index[id] {
                rows[at] = row
            } else {
                index[id] = rows.count
                rows.append(row)
            }
        }
        if !removed.isEmpty {
            let gone: Set<Int> = Set(removed)
            rows.removeAll { row in
                guard let id = row["id"] as? Int else { return false }
                return gone.contains(id)
            }
        }
        if let order {
            var place: [Int: Int] = [:]
            for (at, id) in order.enumerated() where place[id] == nil { place[id] = at }
            var ordered: [[String: Any]?] = Array(repeating: nil, count: order.count)
            var rest: [[String: Any]] = []
            for row in rows {
                if let id = row["id"] as? Int, let at = place[id], ordered[at] == nil {
                    ordered[at] = row
                } else {
                    rest.append(row)
                }
            }
            let placed: [[String: Any]] = ordered.compactMap { $0 }
            rows = placed + rest
        }
        fields["workspaces"] = rows
        if let groups { fields["groups"] = groups }
        for key in ["workspace_revision", "pane_revision", "terminal_revision", "registry_id", "generation"] {
            if let value = delta[key], !(value is NSNull) { fields[key] = value }
        }
        let still: Bool = changed.isEmpty && removed.isEmpty && order == nil && groups == nil
        fields.removeValue(forKey: "tree_revision")
        // A daemon that says the catch-up's revision (read before the tree the delta was cut from):
        // the joined tree with the delta is that tree, so it holds that revision, and the next list
        // is `unchanged` instead of the whole tree again. Else only an empty catch-up keeps the
        // snapshot's revision.
        if let caught = delta["tree_revision"] as? String {
            fields["tree_revision"] = caught
        } else if still, let snapshotRevision {
            fields["tree_revision"] = snapshotRevision
        }
        // The cursor the catch-up gave: the tree is the Mac's at it, so the next list asks only
        // what changed past it (`WorkspaceProjection.cursor`), not the whole tree again.
        fields.removeValue(forKey: "epoch")
        fields.removeValue(forKey: "seq")
        if let epoch = delta["epoch"] as? String, let seq = delta["seq"] as? Int {
            fields["epoch"] = epoch
            fields["seq"] = seq
        }
    }

    /// One `list-workspaces` page's reply.
    /// Whether `reply` is a Mac's `too_large` answer to a whole-tree list (`list-workspaces-snapshot-v1`):
    /// its tree is past the frame cap, and the list is read as snapshot pages instead.
    nonisolated static func isTooLarge(_ reply: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return false }
        let fields = object["data"] as? [String: Any] ?? object
        return fields["too_large"] as? Bool == true
    }

    struct Page {
        var object: [String: Any]
        var data: [String: Any]
        var wrapped: Bool
        var workspaces: [[String: Any]]
        var next: Int?
        /// How many workspaces the list holds (a page says it).
        var total: Int?
        var registryID: String?
        var generation: String?
        var workspaceRevision: Int?
        /// The daemon's tree revision when it read this page (a daemon that says it).
        var pageTreeRevision: String?
        /// The snapshot this page was cut from (`list-workspaces-snapshot-v1`).
        var snapshot: String?
        /// The daemon no longer holds the snapshot this page asked for: the read starts again.
        var snapshotExpired: Bool
        /// The delta cursor a snapshot's first page gives, for the catch-up after the last page.
        var epoch: String?
        var seq: Int?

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
            total = fields["total"] as? Int
            registryID = fields["registry_id"] as? String
            generation = fields["generation"] as? String
            workspaceRevision = fields["workspace_revision"] as? Int
            pageTreeRevision = fields["page_tree_revision"] as? String
            snapshot = fields["snapshot"] as? String
            snapshotExpired = fields["snapshot_expired"] as? Bool == true
            epoch = fields["epoch"] as? String
            seq = fields["seq"] as? Int
        }

        /// This page's reply holding `rows`, each workspace once (by `key`, else `id`), as a whole
        /// tree: with `treeRevision` when the pages were all read at it, else with none.
        /// With `place` (the snapshot's cursor, its first page's `epoch` and `seq`), the tree keeps it:
        /// the rows are the Mac's as of that place, and the next catch-up starts from it.
        func joined(_ rows: [[String: Any]], treeRevision: String? = nil, place: (epoch: String, seq: Int)? = nil) -> Data {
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
            for key in ["next", "total", "tree_revision", "page_tree_revision", "snapshot", "epoch", "seq"] { fields.removeValue(forKey: key) }
            if let treeRevision { fields["tree_revision"] = treeRevision }
            if let place {
                fields["epoch"] = place.epoch
                fields["seq"] = place.seq
            }
            var whole = object
            if wrapped { whole["data"] = fields } else { whole = fields }
            return (try? JSONSerialization.data(withJSONObject: whole)) ?? Data()
        }
    }
}

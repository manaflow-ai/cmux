import Foundation
import OSLog

/// A Mac's Workspaces list as the phone last read it whole, kept on disk with the cursor it was
/// read at, so the next launch or reconnect asks the Mac only for what changed since.
///
/// Before, every launch and every new link read the whole list again as pages: 1,488 workspaces
/// are about 25 pages of 64 KiB, and over a slow relay (about 4 s a page, 2026-12-09) that was
/// 90 s of "Updating…" over dimmed rows to learn, most times, that nothing had changed. The rows
/// the phone showed meanwhile came from its cache, but the cache held no cursor, so there was
/// nothing to ask "since" with.
///
/// What is kept, for each Mac (Application Support, removed at sign-out):
///
/// - the list as the Mac's replies joined it (`tree`: the rows in the Mac's order, its groups,
///   identity and revisions);
/// - the cursor that list is at (`epoch`, `seq`: `workspace-list-delta-v1`);
/// - each row's digest as the Mac said it (`list-workspaces-digest-v1`, 8 characters a row).
///
/// A bind whose Mac has a kept list sends `list-workspaces {since, limit, after: 0}` in its
/// setup's one write (``WorkspaceSync/prepare``), and ``catchUp(_:first:request:progress:)``
/// reads the answer:
///
/// - a delta: the rows that changed, the ids that went, the order when it moved. Nothing changed
///   is one reply of a few hundred bytes, in the setup's round trip. More changed rows than a page
///   holds come as pages (`next`), and the cursor is asked again until one page is the answer.
/// - `since_stale` with digests (the Mac's daemon restarted, or closed more workspaces than it
///   holds removals for): which workspaces there are, in order, with each row's digest. The rows
///   whose digest is kept stay; only the others are read (`rows`), then the cursor it gave is
///   asked for what changed meanwhile. When most rows differ the list is read as pages instead
///   (``refetchShare``).
/// - anything else (a Mac without digests, an error): nil, and the list is read as pages, as before.
///
/// The kept list is only what the next catch-up starts from. What the screen shows until the Mac
/// answers is the phone's cache, marked as last-known, exactly as before: nothing here shows a
/// row as current before the Mac said so.
public struct KeptList: @unchecked Sendable {
    var macID: String
    var epoch: String
    var seq: Int
    /// The whole list's reply, as ``WorkspaceSync/Page/joined(_:treeRevision:)`` makes it.
    var tree: Data
    /// Each row's digest by workspace id.
    var digests: [Int: String]

    /// The Mac's capability for row digests, `rows` and a `since` answered in pages.
    static let capability = "list-workspaces-digest-v1"
    /// A digest is 6 bytes: 8 characters of base64.
    static let digestCharacters = 8
    /// Past this share of the list to read by id, the list is read as pages: pages are cut from
    /// one snapshot and several are on their way at once, rows by id are neither.
    static let refetchShare = 0.6
    /// The `since` rounds one catch-up asks at most (each ends when one page holds the answer).
    static let rounds = 8

    static let log = Logger(subsystem: "dev.cmux.mobile", category: "workspaces-list")

    /// Where a kept list is: the `since` of a `list-workspaces`.
    public struct Cursor: Sendable, Equatable {
        var epoch: String
        var seq: Int
        var params: [String: Any] { ["epoch": epoch, "seq": seq] }
    }

    var cursor: Cursor { Cursor(epoch: epoch, seq: seq) }

    /// The setup's `list-workspaces` for a Mac with a kept list at `cursor`.
    static func setupParams(cursor: Cursor) -> [String: Any] {
        ["since": cursor.params, "limit": WorkspaceSync.wholeListPageLimit, "after": 0]
    }

    /// How far a catch-up is: rows read of the rows it has to read (0 of 0 until it knows).
    struct Progress: Sendable, Equatable {
        var read = 0
        var total = 0
        /// Only rows that differ from the kept list are read (false: the whole list, as pages).
        var changed = true
    }

    /// What a catch-up ended with.
    struct CaughtUp: @unchecked Sendable {
        /// The list now, to keep for the next catch-up.
        var kept: KeptList
        /// Requests sent, the bytes of their replies, rows read, and which way it went.
        var requests = 0
        var bytes = 0
        var rows = 0
        var path = "since"
        /// Nothing differed from the kept list: there is nothing to save again.
        var unchanged = false
    }

    // MARK: - The catch-up

    /// Brings `kept` to the Mac's list now. `first` is the reply to ``setupParams(cursor:)`` when
    /// the setup asked it; `request` sends a `list-workspaces` with the given params. Nil when the
    /// list has to be read as pages (the Mac says no digests, most rows differ, a reply is not
    /// one this reads, or the rows it ends with are not as many as the Mac says).
    static func catchUp(_ kept: KeptList, first: Data? = nil,
                        request: @escaping @Sendable (Data) async throws -> Data,
                        progress: (@Sendable (Progress) async -> Void)? = nil) async throws -> CaughtUp? {
        var out = CaughtUp(kept: kept)
        var held: Data? = first
        var changed = false
        for _ in 0..<rounds {
            let cursor: Cursor = out.kept.cursor
            let since: [String: Any] = cursor.params
            let reply: Data
            if let asked = held {
                reply = asked
                held = nil
            } else {
                reply = try await request(json(setupParams(cursor: cursor)))
                out.requests += 1
            }
            out.bytes += reply.count
            guard let data = fields(reply) else {
                try WorkspaceSync.check(reply)
                return nil
            }
            if data["since_stale"] as? Bool == true {
                guard out.path == "since" else { return nil }
                out.path = "digests"
                guard try await reconcile(&out, stale: data, request: request, progress: progress) else { return nil }
                changed = true
                continue
            }
            guard data["delta"] as? Bool == true else { return nil }
            // The pages of this round's changed rows, then the cursor its first page gave.
            var page: [String: Any] = data
            var pageReply: Data = reply
            var pages = 1
            while true {
                let rows: [[String: Any]] = page["changed"] as? [[String: Any]] ?? []
                let removed: [Any] = page["removed"] as? [Any] ?? []
                if !rows.isEmpty || !removed.isEmpty || page["order"] != nil || page["groups"] != nil { changed = true }
                out.rows += rows.count
                note(digests: page, rows: rows, into: &out.kept.digests)
                out.kept.tree = WorkspaceSync.mergeCatchUp(joined: out.kept.tree, catchUp: pageReply, snapshotRevision: nil)
                guard let next = page["next"] as? Int else { break }
                await progress?(Progress(read: out.rows, total: 0))
                let asked: [String: Any] = ["since": since, "limit": WorkspaceSync.wholeListPageLimit, "after": next]
                pageReply = try await request(json(asked))
                out.requests += 1
                out.bytes += pageReply.count
                guard let more = fields(pageReply), more["delta"] as? Bool == true else { return nil }
                page = more
                pages += 1
            }
            // The first page's order again, over the rows the later pages brought: a workspace made
            // while away whose row came on a later page is named in it.
            if pages > 1, let order = data["order"] as? [Int] {
                let again: [String: Any] = ["delta": true, "changed": [] as [Any], "removed": [] as [Any], "order": order]
                out.kept.tree = WorkspaceSync.mergeCatchUp(joined: out.kept.tree, catchUp: json(["ok": true, "data": again]),
                                                           snapshotRevision: nil)
            }
            guard let epoch = data["epoch"] as? String, let seq = data["seq"] as? Int else { return nil }
            out.kept.epoch = epoch
            out.kept.seq = seq
            guard pages == 1 else { continue }
            // One page held the whole answer: the list is the Mac's at that page's revision. The
            // rows held must be as many as the Mac says it has; else something was missed, and the
            // list is read as pages.
            let ids: [Int] = rowIDs(out.kept.tree)
            if let total = data["total"] as? Int, total != ids.count {
                log.error("workspaces list: the kept list holds \(ids.count, privacy: .public) rows and the Mac \(total, privacy: .public); reading the pages")
                return nil
            }
            guard Set(ids).count == ids.count else { return nil }
            let present: Set<Int> = Set(ids)
            out.kept.digests = out.kept.digests.filter { present.contains($0.key) }
            out.unchanged = !changed
            return out
        }
        return nil
    }

    /// `stale` says which workspaces there are and each row's digest: keeps the rows whose digest
    /// is held, reads the others by id, and leaves `out.kept` as that list at the cursor `stale`
    /// gave. False when the list is to be read as pages instead.
    private static func reconcile(_ out: inout CaughtUp, stale: [String: Any],
                                  request: @escaping @Sendable (Data) async throws -> Data,
                                  progress: (@Sendable (Progress) async -> Void)?) async throws -> Bool {
        guard let order = stale["order"] as? [Int], let text = stale["digests"] as? String,
              let epoch = stale["epoch"] as? String, let seq = stale["seq"] as? Int,
              text.utf8.count == order.count * digestCharacters else { return false }
        let told: [String] = split(text)
        guard var whole = (try? JSONSerialization.jsonObject(with: out.kept.tree)) as? [String: Any] else { return false }
        let wrapped: [String: Any]? = whole["data"] as? [String: Any]
        var tree: [String: Any] = wrapped ?? whole
        var rows: [Int: [String: Any]] = [:]
        for row in tree["workspaces"] as? [[String: Any]] ?? [] {
            if let id = row["id"] as? Int { rows[id] = row }
        }
        var differ: [Int] = []
        for (id, digest) in zip(order, told) where rows[id] == nil || out.kept.digests[id] != digest {
            differ.append(id)
        }
        log.notice("workspaces list: kept rows=\(rows.count, privacy: .public) the Mac's=\(order.count, privacy: .public) differ=\(differ.count, privacy: .public) digest_bytes=\(text.utf8.count, privacy: .public)")
        guard Double(differ.count) <= Double(order.count) * refetchShare else { return false }
        var digests: [Int: String] = Dictionary(zip(order, told), uniquingKeysWith: { first, _ in first })
        var from = 0
        await progress?(Progress(read: 0, total: differ.count))
        while from < differ.count {
            let asked: [String: Any] = ["limit": WorkspaceSync.wholeListPageLimit, "rows": Array(differ[from...])]
            let reply: Data = try await request(json(asked))
            out.requests += 1
            out.bytes += reply.count
            guard let page = fields(reply), let read = page["workspaces"] as? [[String: Any]] else {
                try WorkspaceSync.check(reply)
                return false
            }
            for row in read {
                if let id = row["id"] as? Int { rows[id] = row }
            }
            out.rows += read.count
            note(digests: page, rows: read, into: &digests)
            guard let next = page["next"] as? Int, next > 0 else { break }
            from += next
            await progress?(Progress(read: min(from, differ.count), total: differ.count))
        }
        // In the Mac's order; a row closed while the rows were read has none and is left out
        // (the catch-up from `stale`'s cursor says it went).
        tree["workspaces"] = order.compactMap { rows[$0] }
        for key in ["groups", "workspace_revision", "pane_revision", "terminal_revision", "registry_id", "generation"] {
            if let value = stale[key], !(value is NSNull) { tree[key] = value }
        }
        tree.removeValue(forKey: "tree_revision")
        if wrapped != nil { whole["data"] = tree } else { whole = tree }
        guard let joined = try? JSONSerialization.data(withJSONObject: whole) else { return false }
        out.kept.tree = joined
        out.kept.digests = digests
        out.kept.epoch = epoch
        out.kept.seq = seq
        return true
    }

    // MARK: - Replies

    static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// A reply's fields (its `data`, or itself); nil for an error line or what is not an object.
    static func fields(_ reply: Data) -> [String: Any]? {
        guard let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
              object["ok"] as? Bool != false else { return nil }
        return object["data"] as? [String: Any] ?? object
    }

    static func split(_ digests: String) -> [String] {
        let characters: [Character] = Array(digests)
        return stride(from: 0, to: characters.count - digestCharacters + 1, by: digestCharacters).map {
            String(characters[$0..<($0 + digestCharacters)])
        }
    }

    /// The digests a reply carries for `rows` (in their order), by id. A reply without them, or
    /// with another count, forgets those rows' digests: a row with no digest is read again.
    static func note(digests reply: [String: Any], rows: [[String: Any]], into digests: inout [Int: String]) {
        let ids: [Int] = rows.compactMap { $0["id"] as? Int }
        let told: [String] = (reply["digests"] as? String).map(split) ?? []
        guard told.count == ids.count, ids.count == rows.count else {
            for id in ids { digests.removeValue(forKey: id) }
            return
        }
        for (id, digest) in zip(ids, told) { digests[id] = digest }
    }

    static func rowIDs(_ tree: Data) -> [Int] {
        guard let data = fields(tree) else { return [] }
        return (data["workspaces"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? Int }
    }

    // MARK: - A whole read, kept

    /// Notes what a whole read's replies say for the list to be kept: each row's digest and the
    /// cursor the joined list is at (a snapshot's first page gives one; the catch-up merged after
    /// its last page a later one).
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var digests: [Int: String] = [:]
        private var cursor: (epoch: String, seq: Int)?

        func note(_ reply: Data) {
            guard let data = KeptList.fields(reply) else { return }
            let delta: Bool = data["delta"] as? Bool == true
            let rows: [[String: Any]] = (delta ? data["changed"] : data["workspaces"]) as? [[String: Any]] ?? []
            lock.lock()
            defer { lock.unlock() }
            KeptList.note(digests: data, rows: rows, into: &digests)
            // A page of a snapshot past its first says no cursor; `since_stale` says one the joined
            // list is not at.
            guard let epoch = data["epoch"] as? String, let seq = data["seq"] as? Int,
                  delta || data["snapshot"] != nil else { return }
            cursor = (epoch, seq)
        }

        /// `request`, with each reply noted.
        func noting(_ request: @escaping @Sendable (Data) async throws -> Data) -> @Sendable (Data) async throws -> Data {
            { [self] params in
                let reply: Data = try await request(params)
                note(reply)
                return reply
            }
        }

        /// `whole` (the read's joined list) as a kept list; nil when the read gave no cursor, or
        /// not a digest for every row (a Mac without them: nothing to catch up from).
        func kept(_ whole: Data, macID: String) -> KeptList? {
            lock.lock()
            defer { lock.unlock() }
            guard let cursor else { return nil }
            let ids: [Int] = KeptList.rowIDs(whole)
            let present: Set<Int> = Set(ids)
            let held: [Int: String] = digests.filter { present.contains($0.key) }
            guard held.count == present.count, present.count == ids.count else { return nil }
            return KeptList(macID: macID, epoch: cursor.epoch, seq: cursor.seq, tree: whole, digests: held)
        }
    }

    // MARK: - On disk

    /// Where the kept lists are; nil keeps none (tests set a folder of their own).
    nonisolated(unsafe) static var directory: URL? = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("kept-lists", isDirectory: true)
    private static let io = NSLock()

    private static func name(_ macID: String) -> String {
        String(macID.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
    }

    private static func files(_ macID: String) -> (cursor: URL, tree: URL)? {
        guard let directory, !macID.isEmpty else { return nil }
        let base: String = name(macID)
        return (directory.appendingPathComponent("\(base).cursor.json"), directory.appendingPathComponent("\(base).tree.json"))
    }

    /// The developer switch `workspaces.keptList` set to `off` reads every list as pages, as
    /// before (to compare the two on one phone).
    static var enabled: Bool { UserDefaults.standard.string(forKey: "devswitch.workspaces.keptList") != "off" }

    /// The cursor of `macID`'s kept list: a small file, read before the setup is written.
    static func cursor(_ macID: String) -> Cursor? {
        guard enabled, let files = files(macID) else { return nil }
        io.lock()
        defer { io.unlock() }
        guard let data = try? Data(contentsOf: files.cursor),
              let head = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let epoch = head["epoch"] as? String, let seq = head["seq"] as? Int else { return nil }
        return Cursor(epoch: epoch, seq: seq)
    }

    static func load(_ macID: String) -> KeptList? {
        guard enabled, let files = files(macID) else { return nil }
        io.lock()
        defer { io.unlock() }
        guard let data = try? Data(contentsOf: files.cursor),
              let head = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              head["version"] as? Int == 1,
              let epoch = head["epoch"] as? String, let seq = head["seq"] as? Int,
              let digests = head["digests"] as? [String: String], let size = head["tree_bytes"] as? Int,
              let tree = try? Data(contentsOf: files.tree), tree.count == size else { return nil }
        var byID: [Int: String] = [:]
        for (id, digest) in digests {
            guard let id = Int(id) else { return nil }
            byID[id] = digest
        }
        return KeptList(macID: macID, epoch: epoch, seq: seq, tree: tree, digests: byID)
    }

    /// Writes the list (the cursor's file last, and removed first: a save cut short leaves no
    /// cursor, so the next bind reads the pages).
    func save() {
        guard Self.enabled, let files = Self.files(macID), let directory = Self.directory else { return }
        var byID: [String: String] = [:]
        for (id, digest) in digests { byID[String(id)] = digest }
        let head: [String: Any] = ["version": 1, "epoch": epoch, "seq": seq, "digests": byID, "tree_bytes": tree.count]
        Self.io.lock()
        defer { Self.io.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: files.cursor)
        guard (try? tree.write(to: files.tree, options: .atomic)) != nil else { return }
        try? Self.json(head).write(to: files.cursor, options: .atomic)
    }

    static func forget(_ macID: String) {
        guard let files = files(macID) else { return }
        io.lock()
        defer { io.unlock() }
        try? FileManager.default.removeItem(at: files.cursor)
        try? FileManager.default.removeItem(at: files.tree)
    }

    /// Sign-out: the next account's Macs are read afresh.
    static func forgetAll() {
        guard let directory else { return }
        io.lock()
        defer { io.unlock() }
        try? FileManager.default.removeItem(at: directory)
    }
}

// DEBUG and Demo builds only: the Workspaces paging matrix (verify/paging-matrix/README.md).
#if DEBUG
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import OSLog

/// The Workspaces list read while the Mac changes under it: a batch of changes lands exactly between
/// page k and page k+1 of the phone's whole-list read, and the list the phone then shows must be the
/// Mac's, row for row, with no jump of the row being read.
public enum PagingMatrix {
    /// What the Mac does between two pages.
    public enum Change: String, CaseIterable, Sendable {
        /// The last 100 rows go to the top, then the first 100 to the bottom.
        case farReorder = "far-reorder"
        /// 500 rows the phone already holds close.
        case closeDelivered = "close-delivered"
        /// 500 rows the phone has not read yet close.
        case closeUndelivered = "close-undelivered"
        /// 200 new workspaces at the top.
        case bulkCreate = "bulk-create"
        /// 500 renames across the list, long and short in turn (rows change size).
        case resizingRenames = "resizing-renames"
        /// 60 agents start or stop asking the person (rows enter and leave Needs You).
        case needsYou = "needs-you"
        /// 300 rows change group, and the groups swap places.
        case groupMoves = "group-moves"
        /// Every one of the above, in turn.
        case mixed
        /// Across the place the pages read so far end: 50 rows the phone holds go far down, 50 it
        /// has not read come to the top, 40 new rows are made of which 20 close again at once, and
        /// 50 rows not read yet are renamed.
        case seamMoves = "seam-moves"
        /// A recorded tour: rows in view leave the part read, rows never read arrive in view, a row in view is renamed and one closed.
        case viewportMoves = "viewport-moves"
    }

    /// When the batch lands.
    public enum Point: String, CaseIterable, Sendable {
        case afterFirst = "after-page-1"
        case middle
        case beforeLast = "before-last"

        /// The page (0-based) after which the batch lands, of `pages`.
        public func page(of pages: Int) -> Int {
            switch self {
            case .afterFirst: 0
            case .middle: max(0, pages / 2 - 1)
            case .beforeLast: max(0, pages - 2)
            }
        }
    }

    /// One row of the Mac's list, as the phone must show it.
    public struct Row: Equatable, Sendable {
        public var key: String
        public var name: String
        public var needsYou: Bool
    }
}

/// A Mac whose list a phone reads while it changes (`PagingMatrix`): answers setup, `list-workspaces`
/// as live pages (`after`, cut from the list as it is now) or, with `snapshots`, as the pages of one
/// copy plus the `since` catch-up, and sends the tree events the daemon sends for each change
/// (`workspace-added`, `-closed`, `-moved`, `-renamed`, `-changed` with their entities, and
/// `agent-changed`). Rows are about 640 bytes, cut 100 to a page (a 64 KiB page of the daemon's).
actor PagingMatrixMac: LinkChannel {
    nonisolated let id: UInt32 = 1
    nonisolated let snapshots: Bool
    nonisolated let perPage: Int
    private let change: PagingMatrix.Change
    private let point: PagingMatrix.Point
    private let pageDelay: Double

    private var order: [Int]
    private var names: [Int: String] = [:]
    private var groupOf: [Int: String] = [:]
    /// Agents asking the person (Needs You), and every surface that ever had an agent.
    private var blocked: Set<Int> = []
    private var agents: Set<Int> = []
    private var groups = ["build", "review"]
    private var nextID: Int
    private var workspaceRevision = 1
    private var treeRevision = 1
    private let epoch = "pm-epoch"
    private var seq = 0
    private enum Entry { case changed(Int), removed(Int), order, groups }
    private var ring: [(seq: Int, entry: Entry)] = []
    private var snapshot: (id: String, order: [Int], rows: [Int: [String: Any]], groups: [String], revision: String)?
    private var snapshotsMade = 0

    /// The read now: pages answered, the rows they held, and whether the batch went.
    private var pagesThisRead = 0
    private var delivered: Set<Int> = []
    /// The rows of the pages whose replies went out, the rows an add or a move placed, the rows a
    /// move or a close touched, and the rows of the page being cut.
    private var arrived: Set<Int> = []
    private var placed: Set<Int> = []
    private var touched: Set<Int> = []
    private var cutPage: [Int] = []
    /// The read's snapshot order (kept after its last page is cut) and the rows a move placed.
    private var readOrder: [Int] = []
    private var moved: Set<Int> = []
    private var fired = false
    private var batchPage = -1
    /// The phone's read is over: the last page (live), or the catch-up (snapshots) was answered.
    private(set) var readOver = false
    private(set) var requests: [String] = []

    private var inbox: [Data] = []
    private var receiver: CheckedContinuation<Data?, Never>?
    private var closed = false
    private let log = Logger(subsystem: "dev.cmux.mobile", category: "frames")

    /// How long the pages after the batch wait, so the phone has read the batch's events before the
    /// next page comes: the worst moment for a list that is live while it is read.
    private let holdAfterBatch: Double
    private var holdUntil: Date?
    /// A recorded tour: the batch goes this long after the page before it was asked for (the
    /// list is seen before and after it), and the pages come one after another, `pageDelay` apart.
    private let batchDelay: Double
    private var lastReplyAt = Date.distantPast

    private func fireBatch() {
        applyBatch(change)
        firedAt = Date()
    }
    /// When the batch went.
    private(set) var firedAt: Date?

    init(count: Int, snapshots: Bool, change: PagingMatrix.Change, point: PagingMatrix.Point,
         perPage: Int = 100, pageDelay: Double = 0.03, holdAfterBatch: Double = 0, batchDelay: Double = 0, quiet: Bool = false) {
        self.holdAfterBatch = holdAfterBatch
        self.batchDelay = batchDelay
        self.snapshots = snapshots
        self.change = change
        self.point = point
        self.perPage = perPage
        self.pageDelay = pageDelay
        order = Array(1...count)
        nextID = count + 1
        for id in order {
            names[id] = "Task \(id): \(Self.tasks[id % Self.tasks.count])"
            switch id % 10 {
            case 3: groupOf[id] = "build"
            case 7: groupOf[id] = "review"
            default: break
            }
            // Every 50th row runs an agent; half of them start out asking the person.
            if id % 50 == 0, !quiet {
                agents.insert(id)
                if id % 100 == 0 { blocked.insert(id) }
            }
        }
    }

    private static let tasks = ["Refactor the dialer", "Fix the relay drop", "Add transport tests", "Port the Feed to UIKit",
                                "Profile the terminal", "Review PR #46856", "Write the migration", "Trim the sidebar"]

    /// The Mac's list now, in its order.
    func rows() -> [PagingMatrix.Row] {
        order.map { PagingMatrix.Row(key: Self.key($0), name: names[$0] ?? "", needsYou: blocked.contains($0)) }
    }

    /// The Mac's list now, the keys of the rows the phone can hold (a page that went out held them,
    /// or an event placed them), how many snapshot rows an event moved or closed before their page
    /// went out (the phone cannot tell where their old places are until then), and whether the read is over.
    func truth() -> (rows: [PagingMatrix.Row], known: Set<String>, ghosts: Int, over: Bool) {
        let ghosts = readOrder.filter { !arrived.contains($0) && touched.contains($0) }.count
        return (rows(), Set(arrived.union(placed).map(Self.key)), ghosts, readOver)
    }

    private func went(_ page: [Int]) {
        arrived.formUnion(page)
        if !page.isEmpty { lastWent = Date() }
    }

    private var lastWent = Date.distantPast
    /// A held read (`holdAfterBatch`): after the hold, a page still waits until the list has been
    /// looked at (`looked()`), so the look never races the page; never past `lookCap` seconds after
    /// the page was asked for (the phone gives a reply 15 s).
    private var lookTaken = false
    private var waitingForLook = 0
    private var lookCapAt = Date.distantFuture
    static let lookCap = 13.0

    func looked() { lookTaken = true }

    /// Whether the page asked at `asked` still waits for the look.
    private func waitsForLook(asked: Date) -> Bool {
        holdAfterBatch > 0 && firedAt != nil && !lookTaken && Date().timeIntervalSince(asked) < Self.lookCap
    }

    private func lookWait(_ begins: Bool, asked: Date) {
        waitingForLook += begins ? 1 : -1
        if begins { lookCapAt = min(lookCapAt, asked.addingTimeInterval(Self.lookCap)) }
        if waitingForLook == 0 { lookCapAt = .distantFuture }
    }
    /// No page went in the last 0.3 s and none is due in the next 0.2 s: what the phone shows
    /// can be compared with what it was sent.
    func steady() -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastWent) > 0.3, let holdUntil else { return false }
        if holdUntil.timeIntervalSince(now) > 0.2 { return true }
        // Past the hold, pages wait for the look: nothing is on its way until it is taken.
        return waitingForLook > 0 && lookCapAt.timeIntervalSince(now) > 0.3
    }

    /// The rows the Mac moved during the read: a move can take a row out of the part shown, to come back with its page.
    func movedKeys() -> Set<String> { Set(moved.map(Self.key)) }

    /// The pages a whole read of the list starts with.
    func pageCount() -> Int { (order.count + perPage - 1) / perPage }

    static func key(_ id: Int) -> String { "pm-ws-\(id)" }

    private func row(_ id: Int) -> [String: Any] {
        var tab: [String: Any] = ["surface": id, "kind": "pty", "title": "zsh", "cwd": "/Users/aziz/Development/p\(id)"]
        if agents.contains(id) { tab["title"] = "codex" }
        var row: [String: Any] = [
            "id": id, "key": Self.key(id), "name": names[id] ?? "",
            "screens": [["id": id, "active": true, "active_pane": id,
                         "panes": [["id": id, "active_tab": 0, "tabs": [tab]]]]],
        ]
        if let group = groupOf[id] { row["group"] = group }
        return row
    }

    private var groupsJSON: [[String: Any]] {
        groups.enumerated().map { ["id": $0.element, "name": $0.element, "index": $0.offset] }
    }

    private var revisionText: String { "pm-\(treeRevision)" }

    private func note(_ entry: Entry) {
        seq += 1
        ring.append((seq, entry))
        treeRevision += 1
    }

    // MARK: The batch

    private func applyBatch(_ change: PagingMatrix.Change) {
        switch change {
        case .farReorder:
            for id in Array(order.suffix(100)).reversed() { move(id, to: 0) }
            for id in Array(order.prefix(100)) { move(id, to: order.count - 1) }
        case .closeDelivered, .closeUndelivered:
            let want = change == .closeDelivered
            for id in order.filter({ delivered.contains($0) == want }).prefix(500) { close(id) }
        case .bulkCreate:
            for index in 0..<200 { add("New task \(index)") }
        case .resizingRenames:
            let step = max(1, order.count / 500)
            for (index, id) in stride(from: 0, to: order.count, by: step).map({ order[$0] }).prefix(500).enumerated() {
                names[id] = index % 2 == 0
                    ? "\(index) " + String(repeating: "a much longer task name ", count: 6)
                    : "\(index)"
                note(.changed(id))
                workspaceRevision += 1
                push(["event": "workspace-renamed", "workspace": id, "workspace_revision": workspaceRevision, "entity": row(id)])
            }
        case .needsYou:
            for id in agents.sorted().prefix(60) {
                if blocked.contains(id) { blocked.remove(id) } else { blocked.insert(id) }
                push(["event": "agent-changed", "surface": id, "state": blocked.contains(id) ? "blocked" : "working",
                      "agent": "codex", "updated_at_ms": Int(Date().timeIntervalSince1970 * 1000)])
            }
        case .groupMoves:
            let step = max(1, order.count / 300)
            let choices: [String?] = ["build", "review", nil]
            for (index, id) in stride(from: 0, to: order.count, by: step).map({ order[$0] }).prefix(300).enumerated() {
                groupOf[id] = choices[index % 3]
                note(.changed(id))
                workspaceRevision += 1
                push(["event": "workspace-changed", "workspace": id, "workspace_revision": workspaceRevision, "entity": row(id)])
            }
            groups.reverse()
            note(.groups)
        case .viewportMoves:
            // Rows 2 to 4 of the screen go to the end of the Mac's list (out of the part read).
            for id in Array(order.dropFirst(1).prefix(3)) { move(id, to: order.count - 1) }
            // Four rows from far down the list (never read) come to places 2 to 5.
            for id in Array(order.dropLast(10).suffix(4)) { move(id, to: 1) }
            // A row in view is renamed, one is closed, and a new workspace opens at the top.
            if let id = order.dropFirst(6).first {
                names[id] = "Renamed while the list loads"
                note(.changed(id))
                workspaceRevision += 1
                push(["event": "workspace-renamed", "workspace": id, "workspace_revision": workspaceRevision, "entity": row(id)])
            }
            if let id = order.dropFirst(7).first { close(id) }
            add("New while the list loads")
        case .seamMoves:
            let held = order.filter(delivered.contains)
            let coming = order.filter { !delivered.contains($0) }
            for id in held.suffix(50) { move(id, to: order.count - 1) }
            for id in coming.prefix(50) { move(id, to: 0) }
            for index in 0..<40 {
                add("Seam task \(index)")
                if index % 2 == 0 { close(nextID - 1) }
            }
            for (index, id) in coming.suffix(50).enumerated() {
                names[id] = "Renamed before its page \(index)"
                note(.changed(id))
                workspaceRevision += 1
                push(["event": "workspace-renamed", "workspace": id, "workspace_revision": workspaceRevision, "entity": row(id)])
            }
        case .mixed:
            for part: PagingMatrix.Change in [.resizingRenames, .closeDelivered, .farReorder, .bulkCreate, .closeUndelivered,
                                              .needsYou, .groupMoves] {
                applyBatch(part)
            }
        }
    }

    private func move(_ id: Int, to index: Int) {
        guard let from = order.firstIndex(of: id) else { return }
        order.remove(at: from)
        let to = min(index, order.count)
        order.insert(id, at: to)
        placed.insert(id)
        touched.insert(id)
        moved.insert(id)
        note(.changed(id))
        note(.order)
        workspaceRevision += 1
        push(["event": "workspace-moved", "workspace": id, "index": to, "workspace_revision": workspaceRevision, "entity": row(id)])
    }

    private func close(_ id: Int) {
        guard let at = order.firstIndex(of: id) else { return }
        order.remove(at: at)
        touched.insert(id)
        names[id] = nil
        groupOf[id] = nil
        blocked.remove(id)
        agents.remove(id)
        note(.removed(id))
        note(.order)
        workspaceRevision += 1
        push(["event": "workspace-closed", "workspace": id, "workspace_revision": workspaceRevision])
    }

    private func add(_ name: String) {
        let id = nextID
        nextID += 1
        names[id] = name
        order.insert(id, at: 0)
        placed.insert(id)
        note(.changed(id))
        note(.order)
        workspaceRevision += 1
        push(["event": "workspace-added", "workspace": id, "index": 0, "workspace_revision": workspaceRevision, "entity": row(id)])
    }

    // MARK: list-workspaces

    private func listWorkspaces(_ request: [String: Any]) -> (data: [String: Any], last: Bool) {
        var data: [String: Any] = ["registry_id": "pm-registry", "generation": "pm-gen", "workspace_revision": workspaceRevision]
        if let since = request["since"] as? [String: Any] {
            return (catchUp(since), true)
        }
        if let known = request["known"] as? [String: Any], known["tree_revision"] as? String == revisionText {
            return (["unchanged": true], false)
        }
        guard let limit = request["limit"] as? Int else {
            data["tree_revision"] = revisionText
            data["workspaces"] = order.map(row)
            data["groups"] = groupsJSON
            return (data, false)
        }
        let after = max(0, request["after"] as? Int ?? 0)
        let rows: [Int]
        let cut: [Int: [String: Any]]?
        if after == 0 {
            pagesThisRead = 0
            delivered = []
            arrived = []
            placed = []
            touched = []
        } else {
            pagesThisRead += 1
            // The batch lands between page k and page k+1 of the read: before this page is cut.
            if !fired, pagesThisRead == batchPage + 1 {
                fired = true
                log.notice("PAGING-MATRIX batch \(self.change.rawValue, privacy: .public) before page \(self.pagesThisRead + 1, privacy: .public)")
                if batchDelay > 0 {
                    holdUntil = Date().addingTimeInterval(batchDelay + holdAfterBatch)
                    let wait = batchDelay
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(wait))
                        await self?.fireBatch()
                    }
                } else {
                    fireBatch()
                    if holdAfterBatch > 0 { holdUntil = Date().addingTimeInterval(holdAfterBatch) }
                }
            }
        }
        if request["snapshot"] as? Bool == true, snapshots {
            snapshotsMade += 1
            let copy = Dictionary(uniqueKeysWithValues: order.map { ($0, row($0)) })
            snapshot = ("pm-snap-\(snapshotsMade)", order, copy, groups, revisionText)
            data["epoch"] = epoch
            data["seq"] = seq
        } else if let asked = request["snapshot"] as? String {
            guard snapshot?.id == asked else {
                return (["snapshot_expired": true, "workspaces": [] as [Any], "total": 0], false)
            }
        }
        if let held = snapshot, request["snapshot"] != nil, request["snapshot"] as? Bool != false {
            rows = held.order
            readOrder = held.order
            cut = held.rows
            data["snapshot"] = held.id
            data["page_tree_revision"] = held.revision
            data["groups"] = held.groups.enumerated().map { ["id": $0.element, "name": $0.element, "index": $0.offset] }
        } else {
            rows = order
            cut = nil
            data["groups"] = groupsJSON
        }
        let end = min(rows.count, after + min(limit, perPage))
        let page = Array(rows[min(after, end)..<end])
        delivered.formUnion(page)
        cutPage = page
        data["workspaces"] = page.map { cut?[$0] ?? row($0) }
        data["total"] = rows.count
        if end < rows.count {
            data["next"] = end
        } else if cut != nil {
            snapshot = nil
        }
        if cut == nil, after == 0, end == rows.count { data["tree_revision"] = revisionText }
        return (data, end >= rows.count && cut == nil)
    }

    private func catchUp(_ since: [String: Any]) -> [String: Any] {
        guard since["epoch"] as? String == epoch, let from = since["seq"] as? Int, from <= seq else {
            return ["since_stale": true, "workspaces": [] as [Any], "epoch": epoch, "seq": seq]
        }
        var changed: [Int] = []
        var seen: Set<Int> = []
        var removed: [Int] = []
        var orderChanged = false
        var groupsChanged = false
        for (at, entry) in ring where at > from {
            switch entry {
            case .changed(let id): if seen.insert(id).inserted { changed.append(id) }
            case .removed(let id): removed.append(id)
            case .order: orderChanged = true
            case .groups: groupsChanged = true
            }
        }
        let alive = Set(order)
        var reply: [String: Any] = [
            "delta": true, "epoch": epoch, "seq": seq, "workspaces": [] as [Any],
            "changed": changed.filter(alive.contains).map(row),
            "removed": removed.filter { !alive.contains($0) },
            "tree_revision": revisionText, "workspace_revision": workspaceRevision,
        ]
        if orderChanged { reply["order"] = order }
        if groupsChanged { reply["groups"] = groupsJSON }
        return reply
    }

    // MARK: LinkChannel

    func send(_ data: Data) {
        for line in data.split(separator: 0x0A) {
            guard let request = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = request["id"] as? String else { continue }
            let command = request["cmd"] as? String ?? request["operation"] as? String ?? ""
            requests.append(command)
            var reply: [String: Any] = ["id": id, "ok": true, "data": [String: Any]()]
            var delay = 0.0
            var pageRows: [Int] = []
            switch command {
            case "identify":
                var capabilities = [WorkspaceSync.knownCapability, WorkspaceSync.pagesCapability]
                if snapshots { capabilities.append(WorkspaceSync.snapshotCapability) }
                reply["data"] = ["app": "cmux-tui", "version": "paging-matrix", "protocol": 1, "capabilities": capabilities]
            case "list-workspaces":
                if batchPage < 0 { batchPage = point.page(of: pageCount()) }
                cutPage = []
                let (data, last) = listWorkspaces(request)
                pageRows = cutPage
                reply["data"] = data
                if request["limit"] != nil, request["since"] == nil {
                    delay = max(pageDelay, holdUntil?.timeIntervalSinceNow ?? 0)
                    if batchDelay > 0 {
                        let at = max(Date().addingTimeInterval(delay), lastReplyAt.addingTimeInterval(pageDelay))
                        lastReplyAt = at
                        delay = at.timeIntervalSinceNow
                    }
                }
                if last { readOver = true }
            case "list-agents":
                let now = Int(Date().timeIntervalSince1970 * 1000)
                reply["data"] = ["agents": agents.sorted().map {
                    ["surface": $0, "state": blocked.contains($0) ? "blocked" : "working", "agent": "codex", "updated_at_ms": now]
                }]
            case "list-notifications":
                reply["data"] = ["notifications": [] as [Any]]
            case "sidebar_layout.get":
                reply = ["id": id, "ok": false, "error": ["code": "unsupported", "message": "paging matrix"]]
            default:
                break
            }
            guard var bytes = try? JSONSerialization.data(withJSONObject: reply) else { continue }
            bytes.append(0x0A)
            if delay > 0 {
                let asked = Date()
                // Each page a little after it is asked, as a long list over a link arrives.
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    if await self?.waitsForLook(asked: asked) == true {
                        await self?.lookWait(true, asked: asked)
                        while await self?.waitsForLook(asked: asked) == true { try? await Task.sleep(for: .milliseconds(40)) }
                        await self?.lookWait(false, asked: asked)
                    }
                    await self?.went(pageRows)
                    await self?.push(bytes: bytes)
                }
            } else {
                went(pageRows)
                push(bytes: bytes)
            }
        }
    }

    func receive() async -> Data? {
        if !inbox.isEmpty { return inbox.removeFirst() }
        if closed { return nil }
        return await withCheckedContinuation { receiver = $0 }
    }

    func close(code: String, reason: String) {
        closed = true
        inbox = []
        receiver?.resume(returning: nil)
        receiver = nil
    }

    private func push(_ object: [String: Any]) {
        guard !closed, var bytes = try? JSONSerialization.data(withJSONObject: object) else { return }
        bytes.append(0x0A)
        push(bytes: bytes)
    }

    private func push(bytes: Data) {
        guard !closed else { return }
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: bytes)
        } else {
            inbox.append(bytes)
        }
    }
}

/// One cell of the matrix on the real live path: the fake Mac (`PagingMatrixMac`) bound to a real
/// `WorkspaceSync`, wired to `store` as `LiveCoordinator` wires it (`onTree`, `onFirstRows`, `onRows`).
@MainActor
public final class PagingMatrixRun {
    public let sync: WorkspaceSync
    private let mac: PagingMatrixMac
    private let store: AppStore
    private let macID: String
    /// Store writes from the sync, and the ids each tree write held (a row the Mac kept throughout
    /// that a later write left out is a flash).
    public private(set) var writes = 0
    public private(set) var treeIDs: [[String]] = []
    /// Rows a write held twice.
    public private(set) var duplicateWrites = 0

    /// The list as the store held it between the batch and the next page (a progressive read's worst
    /// moment), against the Mac's list then.
    public struct Mid: Sendable, Codable {
        /// The sync said the rows were live.
        public var live = false
        public var shown = 0
        /// Rows shown that the Mac had closed.
        public var closed = 0
        /// Rows shown with a title the Mac no longer had.
        public var stale = 0
        /// Places where the row shown is not the Mac's row at that place: the rows shown must be
        /// the Mac's first rows, in its order.
        public var prefixErrors = 0
        /// How many more of the Mac's first rows the phone could have shown, and how many snapshot
        /// rows an event moved or closed before their page (each can hold the rows after it back
        /// until that page comes).
        public var short = 0
        public var ghosts = 0
        /// Milliseconds from the batch to the first look at which the list matched the Mac (or to the last look, when it never did).
        public var afterMs = 0
        public var duplicates = 0
        /// Rows of the pages read that the Mac still had and the list did not show.
        public var missing = 0
        /// Rows off the longest run in the Mac's order.
        public var orderErrors = 0
        public var clean: Bool { closed + stale + duplicates + missing + orderErrors + prefixErrors == 0 }
    }
    /// Nil when the read ended before it could be looked at.
    public private(set) var mid: Mid?
    private var midWatch: Task<Void, Never>?

    public init(store: AppStore, macID: String, count: Int, snapshots: Bool, change: PagingMatrix.Change,
                point: PagingMatrix.Point, pageDelay: Double = 0.03, holdAfterBatch: Double = 0, batchDelay: Double = 0,
                quiet: Bool = false) {
        self.store = store
        self.macID = macID
        mac = PagingMatrixMac(count: count, snapshots: snapshots, change: change, point: point,
                              pageDelay: pageDelay, holdAfterBatch: holdAfterBatch, batchDelay: batchDelay, quiet: quiet)
        sync = WorkspaceSync(deviceID: "paging-matrix", deviceName: "iPhone")
        sync.onTree = { [weak self] tree in
            guard let self else { return }
            self.note(tree.workspaces)
            self.store.replaceWorkspaces(macID: self.macID, with: tree.workspaces)
            // The whole list: no longer a part of it, as `LiveCoordinator` says.
            self.store.setMacListPartial(false, macID: self.macID)
            self.store.setMacListReading(false, macID: self.macID)
        }
        sync.onFirstRows = { [weak self] part in
            guard let self, !part.workspaces.isEmpty || self.sync.progressiveLive else { return }
            self.note(part.workspaces)
            self.store.replaceWorkspaces(macID: self.macID, with: part.workspaces)
            // Part of the list, still being read: the list shows its "Loading workspaces…" row.
            self.store.setMacListReading(true, macID: self.macID)
            self.store.setMacListPartial(true, macID: self.macID)
        }
        sync.onRows = { [weak self] tree, ids, _ in
            guard let self else { return }
            self.writes += 1
            self.store.updateWorkspaces(macID: self.macID, rows: self.sync.changedRows(in: tree, ids: ids),
                                        keepingPlaces: self.sync.rowsAheadOfTree)
        }
    }

    private func note(_ rows: [Workspace]) {
        writes += 1
        let ids = rows.map(\.id)
        if Set(ids).count != ids.count { duplicateWrites += 1 }
        treeIDs.append(ids)
    }

    public var snapshots: Bool { mac.snapshots }

    /// Binds the fake Mac: the setup asks for the first page, and the read goes on from there.
    public func start() async {
        WorkspaceSync.notePages(true, macID: macID)
        // A long list read before: the setup asks for one screen of rows first, as the app does from its second read.
        WorkspaceSync.noteLong(snapshots, macID: macID)
        midWatch = Task { @MainActor [weak self] in
            // The last look that was not clean yet: kept if the hold ends before the list matches.
            var last: Mid?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard let self, self.mid == nil else { return }
                // Once the phone has had the batch's events, has none waiting, and no page is on its
                // way (the Mac holds the pages back for a while after the batch: `holdAfterBatch`).
                guard let fired = await self.mac.firedAt, Date().timeIntervalSince(fired) > 0.3 else { continue }
                guard await self.mac.steady() else {
                    // The hold is over: what the last look saw stands.
                    if let last { self.mid = last }
                    if last != nil {
                        await self.mac.looked()
                        return
                    }
                    continue
                }
                guard self.sync.backlog == 0, !self.sync.publicationPending else { continue }
                await self.sync.waitForUpdates()
                guard self.sync.backlog == 0, !self.sync.publicationPending else { continue }
                let truth = await self.mac.truth()
                var mid = self.look(truth.rows, known: truth.known, ghosts: truth.ghosts)
                mid.afterMs = Int(Date().timeIntervalSince(fired) * 1000)
                // Rows of a page that came just before the batch may still be on their way to the
                // screen: looked at again until the list matches (`afterMs` is how long that took).
                if mid.clean {
                    self.mid = mid
                    await self.mac.looked()
                    return
                }
                last = mid
            }
        }
        await sync.bind(mac, macID: macID, owner: MockMacLink())
    }

    /// Waits until the read is over and the sync has drained what the Mac sent, then `quiet` seconds
    /// with no store write. False past `timeout`.
    public func settle(quiet: Double = 1.5, timeout: Double = 120) async -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        var lastWrites = writes
        var quietSince = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < timeout {
            try? await Task.sleep(for: .milliseconds(100))
            let now = ProcessInfo.processInfo.systemUptime
            if writes != lastWrites || sync.backlog > 0 {
                lastWrites = writes
                quietSince = now
                continue
            }
            if await mac.readOver, now - quietSince >= quiet { return true }
        }
        return false
    }

    private func look(_ rows: [PagingMatrix.Row], known: Set<String>, ghosts: Int) -> Mid {
        var mid = Mid(live: sync.progressiveLive)
        let shown = store.workspaces.filter { $0.macID == macID }
        mid.shown = shown.count
        let byKey = Dictionary(rows.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        for workspace in shown {
            if !seen.insert(workspace.id).inserted { mid.duplicates += 1 }
            guard let row = byKey[workspace.id] else {
                mid.closed += 1
                continue
            }
            if workspace.title != row.name { mid.stale += 1 }
        }
        // The rows the phone can show: the Mac's first rows, up to the first it cannot hold yet.
        let could = rows.firstIndex { !known.contains($0.key) } ?? rows.count
        mid.ghosts = ghosts
        mid.short = max(0, could - shown.count)
        mid.missing = ghosts == 0 ? mid.short : 0
        let listed = shown.sorted { ($0.sidebarIndex ?? Int.max) < ($1.sidebarIndex ?? Int.max) }
        for (index, workspace) in listed.enumerated() where index >= rows.count || rows[index].key != workspace.id {
            mid.prefixErrors += 1
        }
        // The Mac-order rows, as the list sorts them: by their place.
        let rank = Dictionary(rows.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = shown.sorted { ($0.sidebarIndex ?? Int.max) < ($1.sidebarIndex ?? Int.max) }.compactMap { rank[$0.id] }
        var tails: [Int] = []
        for value in ordered {
            var low = 0, high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if tails[middle] < value { low = middle + 1 } else { high = middle }
            }
            if low == tails.count { tails.append(value) } else { tails[low] = value }
        }
        mid.orderErrors = ordered.count - tails.count
        return mid
    }

    /// The Mac's list now.
    public func macRows() async -> [PagingMatrix.Row] { await mac.rows() }
    public func movedKeys() async -> Set<String> { await mac.movedKeys() }
    /// When the Mac made its change.
    public var firedAt: Date? { get async { await mac.firedAt } }

    public func requests() async -> [String] { await mac.requests }

    public func stop() async {
        midWatch?.cancel()
        await mac.close(code: "eof", reason: "paging matrix cell done")
        await sync.unbind()
    }
}
#endif

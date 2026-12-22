import CmuxMobileModel
import Foundation

extension WorkspaceRowModel {
    /// A workspace row's values as the list shows them: its status, its Mac's name when Recent mixes Macs, what its
    /// menu offers. `names`: each Mac's name by id; `canArchive`: whether the row's Mac keeps it in its sidebar
    /// document.
    @MainActor static func make(_ ws: Workspace, inbox: WorkspaceInbox, names: [String: String],
                                rights: WorkspaceCreator.MacRights, pending: Set<String>, tracks: Bool, compact: Bool,
                                selected: String?, canArchive: (Workspace) -> Bool) -> WorkspaceRowModel {
        let status = inbox.status(ws)
        let macName = names[ws.macID]
        let canManage = status != .offline && !pending.contains(ws.id) && rights.manage
        let canArrange = canManage && rights.arrange
        let moves = canArrange ? inbox.moves(of: ws) : (up: false, down: false)
        return WorkspaceRowModel(workspace: ws, status: status, macName: inbox.showsMacNames ? macName : nil,
                                 offlineMacName: status == .offline ? macName : nil, isStale: inbox.stale.contains(ws.id),
                                 tracksMacData: tracks, canManage: canManage, canArrange: canArrange,
                                 canDuplicate: canManage && !ws.isHome, canArchive: canArrange && canArchive(ws),
                                 canMoveUp: moves.up, canMoveDown: moves.down,
                                 compact: compact, isSelected: ws.id == selected)
    }
}

/// The rows of the last whole list model, kept in their order so the next whole build of the list hands back each
/// row nothing it is modelled from changed, instead of modelling every row again.
///
/// The Metal list draws the whole list, so its model is every row (`WorkspacesListPages` windows the UIKit list's to a
/// few pages). A Mac's tree with one workspace more or less built the inbox and then the model whole: 5000 row
/// models, each a dozen lookups by id, 8 to 9 ms of the main thread per change at n5000 (list bench, insert-remove,
/// 2026-12-21). A kept row is found where it was (rows come and go a few at a time, so the next row is almost always
/// the next kept one) and reused when its workspace, its status and its selection are the ones it was modelled from,
/// its Move Up / Down run kept its ends, and everything the rows share (`Basis`) is the same.
@MainActor
final class WorkspacesListRowReuse {
    /// What every row is modelled from besides its own workspace, status and selection.
    struct Basis: Equatable {
        var names: [String: String]
        var rights: [String: WorkspaceCreator.MacRights]
        var pending: Set<String>
        var tracks: Bool
        var compact: Bool
        var showsMacNames: Bool
        var stale: Set<String>
    }

    /// A reused build's `patchedMoves`: not an item; the sections may differ from the last model's.
    static let structural = "rows.came.or.went"

    /// A class: a kept row is handed on by reference (a row model is a workspace of a dozen strings, and each copy
    /// retained them all).
    private final class Kept {
        let id: String
        let key: String
        let item: WorkspacesListItem
        let model: WorkspaceRowModel

        init(id: String, key: String, model: WorkspaceRowModel) {
            self.id = id
            self.key = key
            self.model = model
            item = .row(model)
        }

        /// Whether this row is the one a new build would make for `ws` now.
        func holds(_ ws: Workspace, inbox: WorkspaceInbox, selected: String?, ends: Set<String>,
                   flipped: Set<WorkspaceInbox.MoveRunKey>, pinnedChanged: Bool, canArchive: (Workspace) -> Bool) -> Bool {
            guard model.workspace == ws, model.isSelected == (ws.id == selected),
                  model.status == inbox.status(ws) else { return false }
            if ws.isPinned, pinnedChanged, model.canArrange { return false }
            if !ends.isEmpty, model.canArrange, ends.contains(ws.id) { return false }
            // A row of the run's Mac and group outside it (one needing you) moves when the run has two rows or more.
            if !flipped.isEmpty, !ws.isPinned, model.canArrange,
               flipped.contains(WorkspaceInbox.MoveRunKey(macID: ws.macID, groupID: ws.group?.id)) { return false }
            // The Mac's sidebar document is not part of any input: read again for the rows that ask it.
            if model.canArrange, model.canArchive != canArchive(ws) { return false }
            return true
        }
    }

    private var kept: [Kept] = []
    private var keptBasis: Basis?
    private var keptRuns: [WorkspaceInbox.MoveRunKey: WorkspaceInbox.MoveRun] = [:]
    private var keptPinned: [String] = []

    // The build under way.
    private var next: [Kept] = []
    private var usable = false
    /// Rows whose Move Up / Down may differ: the ends of every run that changed, before and after.
    private var ends: Set<String> = []
    /// The runs that went from one row or none to two or more, or back: every row of their Mac and group.
    private var flipped: Set<WorkspaceInbox.MoveRunKey> = []
    /// The pinned rows changed: a pinned row's Move Up / Down reads them all.
    private var pinnedChanged = false
    /// Where the next kept row is expected.
    private var cursor = 0
    private var misses = 0
    /// The kept rows' places by id, made once rows stop being found near the cursor.
    private var places: [String: Int]?

    /// Rows handed back and rows modelled (tests).
    private(set) var reused = 0
    private(set) var made = 0
    /// The build under way hands back kept rows (`begin` found nothing shared changed).
    private(set) var isReusing = false
    /// The keys of the rows the build under way modelled, and of its items that are not rows.
    private(set) var madeKeys: Set<String> = []
    private var others: [String] = []
    /// The version of the owner's last model, when it is the kept build or one patched from it, and the rows the
    /// patches changed since the kept build: a build that reuses rows changed those and `madeKeys` alone.
    private(set) var version: Int?
    private(set) var patchedSince: Set<String> = []
    /// How many rows the last build kept.
    var count: Int { kept.count }

    /// Starts a whole build over `inbox`.
    func begin(_ basis: Basis, inbox: WorkspaceInbox) {
        let pinned = inbox.pinned.map(\.id)
        usable = !kept.isEmpty && basis == keptBasis
        isReusing = usable
        madeKeys = []
        others = []
        if usable {
            let same = inbox.moveRuns == keptRuns
            ends = same ? [] : Self.ends(keptRuns, inbox.moveRuns)
            flipped = same ? [] : Self.flipped(keptRuns, inbox.moveRuns)
            pinnedChanged = pinned != keptPinned
        }
        keptBasis = basis
        keptRuns = inbox.moveRuns
        keptPinned = pinned
        next = []
        next.reserveCapacity(kept.count + 32)
        cursor = 0
        misses = 0
        places = nil
    }

    /// The row of `ws`: the kept one when it still holds, else `make()`'s.
    func row(_ ws: Workspace, inbox: WorkspaceInbox, selected: String?, canArchive: (Workspace) -> Bool,
             make: () -> WorkspaceRowModel) -> (String, WorkspacesListItem) {
        if usable, let at = find(ws.id) {
            let entry = kept[at]
            if entry.holds(ws, inbox: inbox, selected: selected, ends: ends, flipped: flipped, pinnedChanged: pinnedChanged,
                           canArchive: canArchive) {
                reused += 1
                next.append(entry)
                return (entry.key, entry.item)
            }
        }
        made += 1
        let key = WorkspacesListModel.rowID(ws.id)
        if usable { madeKeys.insert(key) }
        let entry = Kept(id: ws.id, key: key, model: make())
        next.append(entry)
        return (key, entry.item)
    }

    /// Ends the build of the model `version`: its rows are the ones kept for the next.
    func end(version: Int) {
        self.version = version
        patchedSince = []
        madeKeys = []
        isReusing = false
        // The rows let go here are mostly the new build's too: releasing them frees only the rows that went.
        kept = next
        next = []
        places = nil
    }

    /// The owner patched its model `from` into `to`, changing `items`.
    func patched(_ items: Set<String>, from: Int?, to: Int) {
        guard let version, version == from else {
            self.version = nil
            return
        }
        self.version = to
        patchedSince.formUnion(items)
    }

    /// The items of `sections` a build that reused rows changed from the owner's last model: every item but the rows
    /// it handed back unchanged (a header's count, a title, a fold are few and always made again). Nil when the build
    /// did not reuse rows or the last model is not one this knows.
    func changedItems() -> (from: Int, items: Set<String>)? {
        guard isReusing, let version else { return nil }
        var items = madeKeys.union(patchedSince)
        items.formUnion(others)
        return (version, items)
    }

    /// The build put an item that is not a row (a title, a header, a Mac line): always made again.
    func noteOther(_ key: String) {
        others.append(key)
    }

    /// Keeps nothing (a windowed model: its rows are not the whole list).
    func reset() {
        version = nil
        patchedSince = []
        guard !kept.isEmpty || keptBasis != nil else { return }
        kept = []
        keptBasis = nil
        keptRuns = [:]
        keptPinned = []
    }

    /// The kept row of `id`: the next one in order, one a few further (rows before it went), or by its place.
    private func find(_ id: String) -> Int? {
        let limit = min(kept.count, cursor + 8)
        var at = cursor
        while at < limit {
            if kept[at].id == id {
                cursor = at + 1
                return at
            }
            at += 1
        }
        // A row new to the list, or one that moved, or rows before it went: the first miss is taken as a new row;
        // from the second the kept rows are found by their places.
        misses += 1
        guard misses > 1 else { return nil }
        if places == nil {
            var map: [String: Int] = [:]
            map.reserveCapacity(kept.count)
            for (index, entry) in kept.enumerated() where map[entry.id] == nil { map[entry.id] = index }
            places = map
        }
        guard let found = places?[id] else { return nil }
        if found >= cursor { cursor = found + 1 }
        return found
    }

    /// The runs with two rows or more in one of `a` and `b` and not in the other.
    static func flipped(_ a: [WorkspaceInbox.MoveRunKey: WorkspaceInbox.MoveRun],
                        _ b: [WorkspaceInbox.MoveRunKey: WorkspaceInbox.MoveRun]) -> Set<WorkspaceInbox.MoveRunKey> {
        var keys: Set<WorkspaceInbox.MoveRunKey> = []
        for key in Set(a.keys).union(b.keys) where ((a[key]?.count ?? 0) > 1) != ((b[key]?.count ?? 0) > 1) {
            keys.insert(key)
        }
        return keys
    }

    /// The ids at the ends of every run that is not the same in `a` and `b`.
    static func ends(_ a: [WorkspaceInbox.MoveRunKey: WorkspaceInbox.MoveRun],
                     _ b: [WorkspaceInbox.MoveRunKey: WorkspaceInbox.MoveRun]) -> Set<String> {
        var ids: Set<String> = []
        for (key, run) in a where b[key] != run {
            ids.insert(run.firstID)
            ids.insert(run.lastID)
        }
        for (key, run) in b where a[key] != run {
            ids.insert(run.firstID)
            ids.insert(run.lastID)
        }
        return ids
    }
}

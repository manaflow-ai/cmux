import CmuxNextDesign
import Foundation
import os

/// Remembers each row's base content (``SidebarLayoutOptions``' `baseRowContent`): a layout pass that redraws the list for
/// one changed row no longer makes the content of every other row again. Making a row's content asks Rust for its lines
/// (an encode, a call and a decode per row); Leo's 649-machine NIGHTLY spent 13 of its 26 list-layout samples there, on
/// every relayout of the whole list (2026-11-29: "cmux is chugging rn").
///
/// The content is a pure function of the key: the row's value, its machine label and the options it reads (`now` is
/// already this minute, or the start of today). The model keeps one cache across passes; all caches compare equal, as
/// ``AgeTextCache`` does: what a cache holds never changes what a layout draws.
///
/// Kept by row: one content per workspace id under each ``Look`` (the list's options; the Cmd-1…9 order's), found by the
/// id and answered only when the whole key is equal, so a changed row takes its old content's place and a list of any
/// size is answered. Kept by the whole key, the cache started over at ``limit`` contents: a list of 5,000 rows (2,100
/// with the order's layout beside the list's) made every row's content again on every pass. Rows that left the list
/// leave the cache at the end of a layout pass (`Table.passEnded`), and a row a splice closes when it does (`forget`).
nonisolated final class RowContentCache: Hashable, Sendable {
    /// The options a row's content reads: one layout pass asks with one look for every row.
    struct Look: Hashable {
        var asTabs: Bool
        var expanded: Bool
        var relative: Bool
        var now: Date
        var preferences: WorkspaceRowPreferences
    }

    struct Key: Hashable {
        var workspace: SidebarWorkspace
        var machine: String?
        var look: Look
    }

    /// The rows one look holds before a pass's end lets any go; kept by the whole key, the contents it starts over at.
    static let limit = 4_096
    /// The looks kept: the list's, the Cmd-1…9 order's, and the list's of the minute or the day before.
    static let looks = 3
    /// `CMUX_NEXT_SIDEBAR_ROW_CONTENT_BY_KEY=1` in the app's environment keeps contents by the whole key, as before.
    static let keepsByRow = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_ROW_CONTENT_BY_KEY"] != "1"

    private let byRow: Bool
    // OSAllocatedUnfairLock: layout runs off the main actor too; a short dictionary read or write, never held across work.
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(byRow: Bool = RowContentCache.keepsByRow) { self.byRow = byRow }

    static func == (_: RowContentCache, _: RowContentCache) -> Bool { true }
    func hash(into _: inout Hasher) {}

    /// How many contents were made, not answered from the cache (tests read it).
    var makes: Int { state.withLock { $0.made } }
    /// How many contents are held, over every look (tests read it).
    var held: Int { state.withLock { state in state.byKey.count + state.tables.reduce(0) { $0 + $1.rows.count } } }

    /// The content for `key`, made by `make` the first time.
    func content(_ key: Key, make: () -> WorkspaceRowContent) -> WorkspaceRowContent {
        let byRow = byRow
        if let hit = state.withLock({ byRow ? $0.hit(key) : $0.byKey[key] }) { return hit }
        let content = make()
        state.withLock { byRow ? $0.keep(content, for: key) : $0.keepByKey(content, for: key) }
        return content
    }

    /// A layout pass ended (`SidebarLayout.make`): each look it asked may let go of rows that left the list.
    func passEnded() {
        guard byRow else { return }
        state.withLock { state in
            for at in state.tables.indices where state.tables[at].asked > 0 { state.tables[at].passEnded() }
        }
    }

    /// The row left the list with no layout pass to end (`SidebarLayout.removeLoose`, a spliced close): every look lets
    /// its content go now. A create, the row's first patch and a close can follow each other with no pass between them.
    /// Kept by the whole key nothing is held by row, and the cache starts over at ``limit``.
    func forget(_ id: WorkspaceID) {
        guard byRow else { return }
        state.withLock { state in
            for at in state.tables.indices { state.tables[at].forget(id) }
        }
    }
}

nonisolated private extension RowContentCache {
    /// One row's content under one look.
    struct Row {
        var workspace: SidebarWorkspace
        var machine: String?
        var content: WorkspaceRowContent
        /// The look's pass that last asked for the row.
        var pass: Int

        /// The content, when `key` is the row and the machine label it was made from; `pass` then asked for it, for
        /// the first time when `first`.
        mutating func answer(_ key: Key, pass asking: Int) -> (content: WorkspaceRowContent, first: Bool)? {
            guard workspace == key.workspace, machine == key.machine else { return nil }
            // An equal row made apart (a structural set decodes every row again): its copy is the one kept from now on,
            // so the next pass compares storage, not every field, and the earlier copy is let go.
            if !workspace.isSameCopy(as: key.workspace) { workspace = key.workspace }
            defer { pass = asking }
            return (content, pass != asking)
        }
    }

    /// One look's rows by workspace id: a row the list draws has one content here, whatever it changed to since.
    struct Table {
        let look: Look
        var rows: [WorkspaceID: Row] = [:]
        /// How many passes asked this look so far, and how many rows the one under way asked for.
        var pass = 0
        var asked = 0
        /// The row count at which a pass's end next lets rows go: twice what the last one kept.
        var room = RowContentCache.limit

        mutating func hit(_ key: Key) -> WorkspaceRowContent? {
            guard let at = rows.index(forKey: key.workspace.id), let (content, first) = rows.values[at].answer(key, pass: pass)
            else { return nil }
            if first { asked += 1 }
            return content
        }

        /// Keeps `content` as the row's, in the place of what an earlier value of the row made.
        mutating func keep(_ content: WorkspaceRowContent, for key: Key) {
            let row = Row(workspace: key.workspace, machine: key.machine, content: content, pass: pass)
            if rows.updateValue(row, forKey: key.workspace.id)?.pass != pass { asked += 1 }
        }

        /// The row left the list outside a pass; `asked` stays the count of the rows the pass under way asked for.
        mutating func forget(_ id: WorkspaceID) {
            if rows.removeValue(forKey: id)?.pass == pass { asked -= 1 }
        }

        /// A pass that asked this look ended. Under `room` rows nothing goes. From there on, the rows that neither this
        /// pass nor the one before asked for go: they left the list (closed, archived, folded away). A pass over a part
        /// of the list (a filter, one patched row) asked for under a quarter of the rows held and lets none go, so the
        /// rows a filter hides are answered when it clears; past twice the room it does, and the table stays bounded.
        mutating func passEnded() {
            let (ended, askedFor) = (pass, asked)
            (pass, asked) = (ended + 1, 0)
            guard rows.count >= room, askedFor * 4 >= rows.count || rows.count >= room * 2 else { return }
            rows = rows.filter { $0.value.pass + 1 >= ended }
            room = max(RowContentCache.limit, rows.count * 2)
        }
    }

    struct State {
        /// By the whole key (`byRow` off): every value a row had is a content of its own.
        var byKey: [Key: WorkspaceRowContent] = [:]
        /// By row: a table per look, the one asked last first.
        var tables: [Table] = []
        var made = 0

        mutating func hit(_ key: Key) -> WorkspaceRowContent? {
            table(key.look) ? tables[0].hit(key) : nil
        }

        mutating func keep(_ content: WorkspaceRowContent, for key: Key) {
            made += 1
            if !table(key.look) {
                // A look past the ones kept takes the place of the one asked longest ago.
                if tables.count >= RowContentCache.looks { tables.removeLast() }
                tables.insert(Table(look: key.look), at: 0)
            }
            tables[0].keep(content, for: key)
        }

        mutating func keepByKey(_ content: WorkspaceRowContent, for key: Key) {
            made += 1
            if byKey.count >= RowContentCache.limit { byKey.removeAll(keepingCapacity: true) }
            byKey[key] = content
        }

        /// Whether `look` has a table, then moved to the front: a pass asks one look for every row.
        private mutating func table(_ look: Look) -> Bool {
            if !tables.isEmpty, tables[0].look == look { return true }
            guard let at = tables.firstIndex(where: { $0.look == look }) else { return false }
            tables.insert(tables.remove(at: at), at: 0)
            return true
        }
    }
}

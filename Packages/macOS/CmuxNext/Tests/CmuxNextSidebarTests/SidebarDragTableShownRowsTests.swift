import CmuxNextCompat
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A drag has a place beside every workspace row the list draws, whatever the mirror was asked last.
///
/// The reducer builds a drag's acceptance over the rows of the mirror's last view, and a drag refuses every row its
/// table lacks. One reader asks a view with no live workspace (whether the Chief draws: `drawnRefs`), which draws no
/// workspace row at all. It runs with every fold of a group, and a fold rebuilds nothing, so after a fold the next
/// drag's table held the groups alone: no gap opened beside any workspace row, and the drop went to the last group
/// edge the card had passed, until some drop made the list project again.
///
/// user 2026-12-08: "many rodianry rows very often cant be reordered ... the gaps in between the rows arentopening
/// up". One line per case: `DRAG-TABLE case=... rows=N missing=N views=N`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct SidebarDragTableShownRowsTests {
    /// Workspaces a, b and c have an item; d and e are live with none (drawn at the end of the machine's list).
    static let live = ["a", "b", "c", "d", "e"].map { SidebarDocWorkspaceRef(sessionID: "s-local", workspaceID: $0) }

    static func group(_ id: String, _ name: String, order: String, collapsed: Bool) -> String {
        #"{"id":"\#(id)","section":"sec_m_s-local","order":"\#(order)","body":{"type":"group","name":"\#(name)","collapsed":\#(collapsed)}}"#
    }

    static func workspace(_ id: String, order: String, parent: String? = nil) -> String {
        let inGroup = parent.map { #""parent":"\#($0)","# } ?? ""
        return #"{"id":"w_\#(id)","section":"sec_m_s-local",\#(inGroup)"order":"\#(order)","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"\#(id)"}}}"#
    }

    /// One machine's list: group One (open) holding workspace a, then workspaces b and c.
    static let document = Data("""
    {"revision":"1","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
     "items":[\(group("g_1", "One", order: "a", collapsed: false)),
              \(workspace("a", order: "a", parent: "g_1")), \(workspace("b", order: "b")), \(workspace("c", order: "c"))]}
    """.utf8)

    /// One echoed batch after the loaded document: `item` written.
    static func batch(writing item: String, id: String) -> Data {
        Data("""
        {"changes":[{"kind":"state_upsert","resource":"sidebar_doc","id":"doc","value":{"revision":"2","previous_revision":"1"}},
                    {"kind":"state_upsert","resource":"sidebar_item","id":"\(id)","value":\(item)}]}
        """.utf8)
    }

    /// The daemon side: it serves `document`, answers every change and places no workspace.
    @MainActor final class Remote: SidebarDocRemote {
        var isAvailable: Bool { true }
        func get() async throws -> Data { SidebarDragTableShownRowsTests.document }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply { SidebarDocReply(revision: 2, inverse: Data("[]".utf8)) }
    }

    /// A store with the document loaded and shown over `live`, as a window has it: the top-items feed has read
    /// whether the Chief draws (the read aside is asked again from then on), and the list has projected since.
    static func shown() async throws -> SidebarDocStore {
        let store = SidebarDocStore(remote: Remote())
        store.refresh()
        await store.settled()
        try #require(store.isActive, "the store did not load the document: \(store.pendingDescription)")
        _ = store.placesItem(with: .builtIn(.chief))
        store.show(live: live)
        await store.settled()
        return store
    }

    /// The keys of the workspace rows the list draws. A drag with nothing read aside has a place beside each: the
    /// state every case below starts from.
    static func workspaceRows(_ store: SidebarDocStore) throws -> [String] {
        let rows = try #require(store.rows(SidebarViewRequest(live: live)), "the mirror answered no rows")
        let keys = rows.filter { $0.ref != nil }.map(\.key)
        try #require(keys.count == live.count, "the list draws \(keys.count) workspace rows of \(live.count): \(rows.map(\.key))")
        let table = store.acceptance(dragging: ["w_b"])
        try #require(keys.allSatisfy { table[$0] != nil }, "a drag with nothing read aside lacks a workspace row: \(table.keys.sorted())")
        return keys
    }

    /// The view calls the mirror was asked so far (`SidebarMirror.calls`). Read with no suspension between two reads,
    /// so nothing else on the main actor adds to the difference.
    static var views: Int { SidebarMirror.calls["view", default: 0] }

    /// One drag's begin: the workspace rows its table lacks, and the views the mirror was asked for it.
    static func drag(_ item: String, over rows: [String], in store: SidebarDocStore) -> (missing: [String], views: Int) {
        let before = views
        let table = store.acceptance(dragging: [item])
        return (rows.filter { table[$0] == nil }, views - before)
    }

    static func line(_ name: String, _ rows: [String], _ drag: (missing: [String], views: Int)) {
        print("DRAG-TABLE case=\(name) rows=\(rows.count) missing=\(drag.missing.count) views=\(drag.views)")
    }

    /// The bug: a group folded by its header, then a workspace row dragged.
    @Test func aDragAfterAFoldHasAPlaceBesideEveryWorkspaceRow() async throws {
        let store = try await Self.shown()
        let rows = try Self.workspaceRows(store)
        store.setGroupCollapsed("g_1", true) {}
        let first = Self.drag("w_b", over: rows, in: store)
        Self.line("fold", rows, first)
        #expect(first.missing.isEmpty, "after a fold the drag's table lacks \(first.missing.count) of \(rows.count) workspace rows: \(first.missing)")
        #expect(first.views == 1, "the first drag after a fold asked \(first.views) views, not the one that brings the list's rows back")
        // The rows are the list's again: the next drag asks no view.
        let second = Self.drag("w_c", over: rows, in: store)
        Self.line("fold-next-drag", rows, second)
        #expect(second.missing.isEmpty, "the second drag's table lacks \(second.missing)")
        #expect(second.views == 0, "a drag with nothing read aside since the last one asked \(second.views) view(s)")
        // The daemon's answer changes nothing of it.
        await store.settled()
        let answered = Self.drag("w_b", over: rows, in: store)
        Self.line("fold-answered", rows, answered)
        #expect(answered.missing.isEmpty, "after the fold's answer the drag's table lacks \(answered.missing)")
    }

    /// A batch that writes an item that is no workspace runs the same read: a fold echoed from another window
    /// (nothing is rebuilt for it), and a new group (the list projects again, off the main actor: a drag begun before
    /// that projection lands reads what the batch left). No `show` follows the batch here.
    @Test(arguments: ["fold-echo", "group-added"])
    func aDragRightAfterABatchHasAPlaceBesideEveryWorkspaceRow(batch name: String) async throws {
        let store = try await Self.shown()
        let rows = try Self.workspaceRows(store)
        let item = name == "fold-echo" ? Self.group("g_1", "One", order: "a", collapsed: true)
            : Self.group("g_2", "Two", order: "d", collapsed: false)
        store.receive(batch: Self.batch(writing: item, id: name == "fold-echo" ? "g_1" : "g_2"))
        let drag = Self.drag("w_b", over: rows, in: store)
        Self.line(name, rows, drag)
        #expect(drag.missing.isEmpty, "after the batch the drag's table lacks \(drag.missing.count) of \(rows.count) workspace rows: \(drag.missing)")
        #expect(drag.views <= 1, "the drag asked \(drag.views) views to bring the list's rows back, not one")
    }

    /// A drag with nothing read aside costs what it did: its begin asks the mirror no view.
    @Test func aDragWithNothingReadAsideAsksNoView() async throws {
        let store = try await Self.shown()
        let rows = try Self.workspaceRows(store)
        let drag = Self.drag("w_c", over: rows, in: store)
        Self.line("quiet", rows, drag)
        #expect(drag.missing.isEmpty, "the drag's table lacks \(drag.missing)")
        #expect(drag.views == 0, "a drag after the list's own view asked \(drag.views) view(s) at its begin")
    }
}

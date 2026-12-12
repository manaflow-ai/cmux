@testable import CmuxNextSidebar
import Foundation
import Testing

/// A window applies every fold the document confirmed, not the newest batch's alone. A fold is view state: the
/// window shows its own click at once and holds it until the document's echo (`SidebarRowEdits.foldShown`), and
/// while it holds one it ignores a fold of that group to the other value (an earlier echo must not undo a click).
///
/// Collapse Others and Collapse All fold several groups in one turn, and the document answers one batch per group.
/// The window is woken once for such a burst. It read the last batch only, so every other group's fold stayed held
/// with nothing left to end it, and a fold of one of those groups made by another client (the command line, another
/// window, another device) was then ignored: the group kept its old look until the rows were next rebuilt.
/// One line per step: `FOLD-ECHO-BURST step=... held=N middle=open|folded`.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct SidebarFoldEchoBurstTests {
    static let groups = [("g_a", "a"), ("g_b", "b"), ("g_c", "c")]

    static func item(_ id: String, order: String, collapsed: Bool) -> String {
        #"{"id":"\#(id)","section":"sec_m_s-local","order":"\#(order)","body":{"type":"group","name":"\#(id)","collapsed":\#(collapsed)}}"#
    }

    /// The document: three open groups.
    static var document: Data {
        let items = groups.map { item($0.0, order: $0.1, collapsed: false) }.joined(separator: ",")
        return Data(#"{"revision":"1","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],"items":[\#(items)]}"#.utf8)
    }

    /// One batch that changes the fold of one group and nothing else, taking the document to `revision`.
    static func batch(_ group: (String, String), collapsed: Bool, revision: Int) -> Data {
        Data(#"""
        {"changes":[{"kind":"state_upsert","resource":"sidebar_doc","id":"doc","value":{"revision":"\#(revision)","previous_revision":"\#(revision - 1)"}},
                    {"kind":"state_upsert","resource":"sidebar_item","id":"\#(group.0)","value":\#(item(group.0, order: group.1, collapsed: collapsed))}]}
        """#.utf8)
    }

    /// The daemon side: it serves the document; the test plays its batches.
    @MainActor final class Remote: SidebarDocRemote {
        var isAvailable: Bool { true }
        func get() async throws -> Data { SidebarFoldEchoBurstTests.document }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
    }

    /// Gives the window's follower its turn: until `done`, or a second at most.
    static func turn(until done: () -> Bool) async {
        for _ in 0..<200 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func everyFoldOfABurstIsConfirmedAndALaterOutsideFoldShows() async throws {
        let remote = Remote()
        let store = SidebarDocStore(remote: remote)
        store.refresh()
        await store.settled()
        try #require(store.isActive, "the document did not load")

        let ids = Self.groups.map { GroupID($0.0) }
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let nodes = ids.map { id in
            SidebarNode.group(SidebarGroup(id: id, name: id.rawValue, color: .green,
                                           workspaces: [SidebarWorkspace(id: WorkspaceID("w-\(id.rawValue)"), title: id.rawValue)]))
        }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)])
        let edits = SidebarRowEdits(model: model, redraw: {}, confirmedFold: { _, _ in })
        edits.followFolds(of: store)
        try? await Task.sleep(for: .milliseconds(20)) // the follower starts and waits, as in a window open for a while
        let held = { ids.filter { edits.holdsFold($0, collapsed: true) }.count }
        let middle = { model.group(ids[1])?.isCollapsed == true ? "folded" : "open" }

        // Collapse Others: the window folds each group at once and holds the fold until its echo.
        for id in ids { edits.foldShown(id, collapsed: true) }
        #expect(held() == 3)
        // The document answers one batch per group, and all three reach the app in one turn.
        for (index, group) in Self.groups.enumerated() { store.receive(batch: Self.batch(group, collapsed: true, revision: 2 + index)) }
        await Self.turn { held() == 0 }
        print("FOLD-ECHO-BURST step=burst held=\(held()) middle=\(middle())")
        #expect(held() == 0, "\(held()) of the three folds are still held after the document confirmed all three")
        #expect(ids.allSatisfy { model.group($0)?.isCollapsed == true }, "a confirmed fold changed a group's look")

        // Another client opens the middle group: this window shows it.
        store.receive(batch: Self.batch(Self.groups[1], collapsed: false, revision: 5))
        await Self.turn { model.group(ids[1])?.isCollapsed == false }
        print("FOLD-ECHO-BURST step=outside-open held=\(held()) middle=\(middle())")
        #expect(model.group(ids[1])?.isCollapsed == false, "the middle group was opened by another client and this window still shows it folded")
        #expect(model.group(ids[0])?.isCollapsed == true)
        #expect(model.group(ids[2])?.isCollapsed == true)
    }

    /// The store keeps a bounded number of fold batches. A reader further behind than that is told so, and takes
    /// every confirmed fold as one batch: the same answer for a window that holds no newer click.
    @Test func aReaderBehindTheKeptBatchesTakesEveryConfirmedFold() async throws {
        let store = SidebarDocStore(remote: Remote())
        store.refresh()
        await store.settled()
        try #require(store.isActive, "the document did not load")
        let batches = { (seen: UInt64) in store.foldLog.since(seen, at: store.foldRevision) }
        #expect(batches(store.foldRevision) == [])

        // The first group is folded and opened again, one batch each, one more time than the store keeps.
        let count = SidebarDocFoldLog.limit + 1
        for index in 0..<count { store.receive(batch: Self.batch(Self.groups[0], collapsed: index % 2 == 0, revision: 2 + index)) }
        try #require(store.foldRevision == UInt64(count), "a batch was not taken as a fold alone")
        #expect(batches(store.foldRevision - 2) == [["g_a": false], ["g_a": true]], "the last two batches, oldest first")
        #expect(batches(1)?.count == SidebarDocFoldLog.limit)
        #expect(batches(0) == nil, "more batches were read than the store keeps")
        #expect(store.lastFolds == ["g_a": true])
        #expect(store.groupFolds["g_a"] == true, "the confirmed folds a reader that far behind takes")
    }
}

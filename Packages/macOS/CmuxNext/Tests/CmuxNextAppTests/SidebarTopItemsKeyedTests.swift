import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Observation
import Testing

/// Three readers that each re-read the whole session on one small change, in Aziz's 1,451-workspace session:
/// - every window's top-items feed (`SidebarModel.followTopItems`) read the sidebar document's `version` and asked
///   the mirror for every row (one JSON encode of every live workspace and one Rust call) to learn whether the Chief
///   is placed, and read the window's whole `layout`, on every workspace made, closed or moved (270-360 ms hangs);
/// - the Priority view walked every workspace, screen, pane and tab for the sessions open tabs show;
/// - a sidebar row read every Priority mark (`AgentPriorityMarks.state`), and a mark wrote the whole struct even
///   when it changed nothing.
///
/// Counts, never times, at 200 and at 2,000 workspaces: one change wakes the same small number of readers at both.
/// Each test prints what the old read cost in the same session.
@MainActor @Suite(.serialized)
struct SidebarTopItemsKeyedTests {
    /// Counts the changes a read is told of, re-arming after each (onChange runs before the write lands).
    @MainActor final class Wakes {
        var count = 0
        func watch(_ read: @escaping @MainActor @Sendable () -> Void) {
            withObservationTracking { read() } onChange: { [self] in
                MainActor.assumeIsolated {
                    count += 1
                    Task { @MainActor in self.watch(read) }
                }
            }
        }
    }

    /// Runs the main actor's queue until `fact` holds: yields, no wait for time to pass (the limit only ends a red run).
    private static func until(_ fact: () -> Bool) async -> Bool {
        let clock = ContinuousClock(), limit = clock.now.advanced(by: .seconds(60))
        while !fact() {
            guard clock.now < limit else { return false }
            await Task.yield()
        }
        return true
    }

    /// Lets the re-arm tasks and any stream hop run.
    private static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // MARK: The sidebar document's Chief

    private static func workspaceItem(_ index: Int) -> String {
        #"{"id": "w_\#(index)", "section": "sec_m_s1", "order": "\#(String(format: "b%06ld", index))", "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": "ws_\#(index)"}}}"#
    }

    /// This Mac's list: the Work group holding the Chief, then `workspaces` workspaces.
    private static func document(workspaces: Int) -> Data {
        let items = [#"{"id": "g_work", "section": "sec_m_s1", "order": "a", "body": {"type": "group", "name": "Work"}}"#,
                     #"{"id": "itm_chief", "section": "sec_m_s1", "parent": "g_work", "order": "a", "body": {"type": "builtin", "id": "chief"}}"#]
            + (1...workspaces).map(workspaceItem)
        return Data("""
        {"revision": "1", "sections": [{"id": "sec_m_s1", "kind": {"type": "machine", "session_id": "s1"}}],
         "items": [\(items.joined(separator: ",\n"))]}
        """.utf8)
    }

    /// One batch at `revision` (after `revision - 1`) with `changes`.
    private static func batch(_ revision: Int, _ changes: [String]) -> Data {
        Data("""
        {"changes": [{"kind": "state_upsert", "resource": "sidebar_doc", "id": "doc", "value": {"revision": "\(revision)", "previous_revision": "\(revision - 1)"}},
                     \(changes.joined(separator: ",\n"))]}
        """.utf8)
    }

    private static func upsert(_ item: String, id: String) -> String {
        #"{"kind": "state_upsert", "resource": "sidebar_item", "id": "\#(id)", "value": \#(item)}"#
    }

    /// A workspace made, one moved and one closed wake no reader of the Chief's placement and ask the mirror for no
    /// row; the Chief's own removal wakes it once.
    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func aWorkspaceMadeMovedOrClosedAsksNoRowsForTheChief(workspaces: Int) async throws {
        let store = SidebarDocStore(remote: SidebarGroupDragRailTests.Remote(document: Self.document(workspaces: workspaces)))
        store.refresh()
        try #require(await Self.until { store.isActive }, "the store did not load the document")
        let chief = LayoutItemRef.builtIn(.chief)
        try #require(store.placesItem(with: chief), "the document's Chief does not count as placed")

        let placement = Wakes(), version = Wakes()
        placement.watch { _ = store.placesItem(with: chief) }
        version.watch { _ = store.version } // what the old read observed
        let rows = SidebarMirror.calls["view", default: 0]
        let moved = Self.workspaceItem(1).replacingOccurrences(of: "b000001", with: "c000001")
        store.receive(batch: Self.batch(2, [Self.upsert(Self.workspaceItem(workspaces + 1), id: "w_\(workspaces + 1)")]))
        await Self.settle() // each reader re-arms before the next change
        store.receive(batch: Self.batch(3, [Self.upsert(moved, id: "w_1")]))
        await Self.settle()
        store.receive(batch: Self.batch(4, [#"{"kind": "state_delete", "resource": "sidebar_item", "id": "w_2"}"#]))
        await Self.settle()
        try #require(store.records.items["w_\(workspaces + 1)"] != nil && store.records.items["w_2"] == nil,
                     "fixture: the batches did not apply")
        let asked = SidebarMirror.calls["view", default: 0] - rows
        print("top items, \(workspaces) workspaces, a workspace made, moved and closed: the Chief's readers woke \(placement.count) times and asked the mirror for \(asked) row lists (before: woke \(version.count) times, each a row list of every workspace, per window)")
        #expect(version.count == 3, "fixture: the batches moved `version` \(version.count) times")
        #expect(placement.count == 0, "with \(workspaces) workspaces, workspace changes woke the Chief's readers \(placement.count) times")
        #expect(asked == 0, "with \(workspaces) workspaces, workspace changes asked the mirror for \(asked) row lists")
        #expect(store.placesItem(with: chief))

        // The Chief's own change still tells its readers, once.
        store.receive(batch: Self.batch(5, [#"{"kind": "state_delete", "resource": "sidebar_item", "id": "itm_chief"}"#]))
        await Self.settle()
        #expect(placement.count == 1, "the Chief's removal woke its readers \(placement.count) times")
        #expect(!store.placesItem(with: chief), "the removed Chief still counts as placed")
    }

    /// The window's layout is rewritten per batch (its revision moves): a reader of the Chief and Home in it wakes
    /// only when one of them comes or goes.
    @Test(arguments: [200, 2_000])
    func aLayoutRewriteWakesNoChiefOrHomeReader(workspaces: Int) async {
        func layout(_ revision: UInt64, pinned: Int, chief: Bool = true) -> SidebarLayoutDocument {
            let top = (chief ? [LayoutItem(id: LayoutItemID("itm_chief"), ref: .builtIn(.chief))] : [])
                + (1...pinned).map { LayoutItem(id: LayoutItemID("w_\($0)"), ref: .workspace("s1:ws_\($0)")) }
            return SidebarLayoutDocument(revision: revision, sections: [
                LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, items: top),
            ])
        }
        let model = SidebarModel()
        model.layout = layout(1, pinned: workspaces)
        let anchors = Wakes(), whole = Wakes()
        anchors.watch { _ = SidebarTransientItem.chiefAnchors.contains { model.layoutRefs.places($0) } }
        whole.watch { _ = model.layout.firstItem(with: .builtIn(.chief)) } // the old read
        #expect(model.layoutRefs.places(.builtIn(.chief)))
        model.layout = layout(2, pinned: workspaces)
        await Self.settle() // each reader re-arms before the next change
        model.layout = layout(3, pinned: workspaces + 1)
        await Self.settle()
        print("top items, \(workspaces) pinned workspaces, two layout rewrites: Chief/Home readers woke \(anchors.count) times (whole-layout reader: \(whole.count))")
        #expect(whole.count == 2, "fixture: the whole layout was rewritten \(whole.count) times")
        #expect(anchors.count == 0, "layout rewrites that keep the Chief woke its readers \(anchors.count) times")
        model.layout = layout(4, pinned: workspaces + 1, chief: false)
        await Self.settle()
        #expect(anchors.count == 1)
        #expect(!model.layoutRefs.places(.builtIn(.chief)))
    }

    // MARK: Priority marks

    private static func lane(_ id: String) -> AgentActivityLane {
        AgentActivityLane(id: id, name: id, title: "Agent", peer: nil, parent: nil, state: .idle,
                          since: Date(timeIntervalSince1970: 1_000), error: nil, harness: "claude", step: "",
                          cwd: "/tmp")
    }

    /// One chat marked read wakes only the rows that read that chat's mark; the same mark again wakes nobody.
    @Test(arguments: [200, 2_000])
    func oneMarkWakesOnlyItsChatsRow(lanes count: Int) async {
        let marks = AgentPriorityMarks(defaults: nil)
        let rows = Wakes(), all = Wakes()
        for index in 0..<count { rows.watch { _ = marks.readStamp("s-\(index)") } }
        all.watch { _ = marks.state } // the old row read, and the Priority view's
        marks.markRead(Self.lane("s-\(count / 2)"))
        await Self.settle()
        print("priority marks, \(count) chats, one marked read: row readers woke \(rows.count) (whole-marks readers: \(all.count) each, before every row was one)")
        #expect(rows.count == 1, "with \(count) chats, one mark woke \(rows.count) row readers")
        #expect(all.count == 1)
        #expect(marks.readStamp("s-\(count / 2)") == AgentPriorityMarks.stamp(Self.lane("s-\(count / 2)")))

        marks.markRead(Self.lane("s-\(count / 2)"))
        marks.setCollapsed(false)
        marks.setFilter(.all)
        marks.setArchivedOpen(false)
        marks.unarchive("s-1")
        await Self.settle()
        #expect(rows.count == 1, "marks that change nothing woke row readers")
        #expect(all.count == 1, "marks that change nothing woke whole-marks readers \(all.count - 1) times")

        marks.prune(keeping: [])
        await Self.settle()
        #expect(rows.count == 2, "a pruned read mark did not tell its row")
        #expect(marks.readStamp("s-\(count / 2)") == nil)
    }

    // MARK: Sessions open tabs show

    /// `workspaces` workspaces, each one agent chat tab showing session `s-<n>`.
    private static func chatStore(workspaces: Int) throws -> DaemonStore {
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "opened"), generationChanged: true))
        store.apply(snapshot: DaemonTree(workspaces: (1...workspaces).map { workspace in
            var chat = TabSnapshot(surface: SurfaceID(rawValue: UInt64(workspace) * 10), tabResourceID: ResourceID(rawValue: "tab_\(workspace)"),
                                   kind: .conversation, title: "chat \(workspace)", browserRenderer: "frontend")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:opened", session: "s-\(workspace)", harness: nil))
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace) * 10 + 1), resourceID: ResourceID(rawValue: "pane_\(workspace)"), tabs: [chat])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: nil,
                                     resourceID: ResourceID(rawValue: "ws_\(workspace)"), name: "w\(workspace)", screens: [screen])
        }))
        try #require(store.liveTabs.count == workspaces, "fixture: \(store.liveTabs.count) of \(workspaces) tabs")
        return store
    }

    /// One tab that switches its chat touches that tab and its two sessions, and wakes only the reader of the
    /// session it left.
    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func oneTabsChatSwitchTouchesItsSessionsOnly(workspaces: Int) async throws {
        let store = try Self.chatStore(workspaces: workspaces)
        let opened = AgentOpenedSessions()
        opened.follow(tabs: { store.liveTabs }, session: { $0.agentSession?.session })
        defer { opened.stop() }
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) { _ = opened.contains("s-1") }
        try #require(await Self.until { opened.contains("s-1") && opened.contains("s-\(workspaces)") },
                     "the first tab list never arrived")
        let readers = Wakes()
        for workspace in 1...workspaces { readers.watch { _ = opened.contains("s-\(workspace)") } }

        let switched = workspaces / 2
        let tab = try #require(store.liveTabs.first { $0.agentSession?.session == "s-\(switched)" })
        work.reset()
        tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:opened", session: "s-new", harness: nil))
        try #require(await Self.until { opened.contains("s-new") }, "the switched tab's new chat never counted open")
        await Self.settle()
        let steps = work.byStep
        print("opened sessions, \(workspaces) tabs, one tab switches its chat: joined \(steps["AgentOpenedSessions.join"] ?? 0) sessions, mapped \(steps["ObservedItems.map"] ?? 0) tabs, listed \(steps["ObservedItems.list"] ?? 0); session readers woke \(readers.count) (before: every Priority panel walked all \(workspaces) tabs)")
        #expect(!opened.contains("s-\(switched)"), "the session the tab left still counts open")
        #expect(steps["AgentOpenedSessions.join"] == 2, "one switch joined \(steps["AgentOpenedSessions.join"] ?? 0) sessions")
        #expect(steps["ObservedItems.map"] == 1, "one switch mapped \(steps["ObservedItems.map"] ?? 0) tabs")
        #expect(steps["ObservedItems.list"] == nil, "one switch passed over the tab list: \(steps)")
        #expect(readers.count == 1, "with \(workspaces) tabs, one switch woke \(readers.count) session readers")
    }
}

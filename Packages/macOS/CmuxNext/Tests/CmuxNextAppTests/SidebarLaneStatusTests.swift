import CmuxNextAgentActivity
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
import CmuxNextSidebar
import Testing
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp

/// Leo 2026-10-15: each agent session's sidebar row shows its live status (working, waiting on
/// you, failed, idle) from the acpmux lane `_acpmux/watch` reports (`AgentLaneStore`), whatever
/// harness runs the chat, behind the Debug toggle `sidebar.laneStatus`.
@MainActor @Suite(.serialized) struct SidebarLaneStatusTests {
    static let host = "install:lane-status"

    /// A workspace whose one tab is an agent chat of `session` on this Mac.
    static func workspace(_ id: UInt64, _ name: String, session: String, harness: String) -> WorkspaceSnapshot {
        var tab = TabSnapshot(surface: SurfaceID(rawValue: id), kind: .conversation, cwd: nil)
        tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: session, harness: harness))
        let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [tab])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: name, screens: [screen])
    }

    /// A stale local agent tab can share a workspace with a live terminal tab.
    static func workspaceWithTerminal(_ id: UInt64, _ name: String, session: String, harness: String) -> WorkspaceSnapshot {
        var workspace = workspace(id, name, session: session, harness: harness)
        workspace.screens[0].panes[0].tabs.append(TabSnapshot(surface: SurfaceID(rawValue: id + 100), kind: .pty))
        return workspace
    }

    /// One `_acpmux/watch` session summary's lane.
    static func lane(_ session: String, _ state: String) throws -> AgentActivityLane {
        try #require(AgentActivityLane.of(summary: ["sessionId": session, "name": session, "lane": ["state": state]]))
    }

    /// Four chats of four harnesses, one per lane state, and nothing in the turn store.
    @MainActor struct Fixture {
        let store = DaemonStore()
        let turns = AgentTurnStateStore()
        let lanes = AgentLaneStore()

        init() throws {
            store.apply(snapshot: DaemonTree(workspaces: [
                SidebarLaneStatusTests.workspace(1, "working", session: "s-working", harness: "claude"),
                SidebarLaneStatusTests.workspace(2, "waiting", session: "s-waiting", harness: "codex"),
                SidebarLaneStatusTests.workspace(3, "failed", session: "s-failed", harness: "opencode"),
                SidebarLaneStatusTests.workspace(4, "idle", session: "s-idle", harness: "gemini"),
            ]))
            turns.localHost = SidebarLaneStatusTests.host
            for (session, state) in [("s-working", "working"), ("s-waiting", "input"), ("s-failed", "failed"), ("s-idle", "idle")] {
                lanes.lanes[session] = try SidebarLaneStatusTests.lane(session, state)
            }
        }

        func sections(_ rows: SidebarMapping.RowSource? = nil,
                      workspaceFilter: @escaping (WorkspaceModel) -> Bool = { _ in true }) -> [SidebarRowSection] {
            SidebarMapping.shared.sections(store.sidebarSections, machine: SidebarMachine(id: .local, name: "This Mac", kind: .local),
                                           rowSource: SidebarLaneStatus.applying(rows, lanes: lanes, turns: turns),
                                           workspaceFilter: workspaceFilter)
        }
    }

    static func activity(_ sections: [SidebarRowSection]) -> [String: StatusIndicatorState] {
        Dictionary(uniqueKeysWithValues: sections.flatMap(\.workspaces).map { ($0.title, $0.activity) })
    }

    /// Runs `body` with `sidebar.laneStatus` set to `on`, then clears it. Active without a file: nothing is written.
    static func withLaneStatus(_ on: Bool, _ body: () throws -> Void) rethrows {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let key = SidebarTunables.laneStatus.key
        TunableStore.shared.set(key, .bool(on))
        defer { TunableStore.shared.set(key, nil) }
        try body()
    }

    @Test func eachRowShowsItsLanesState() throws {
        let fixture = try Fixture()
        try Self.withLaneStatus(true) {
            let model = SidebarModel(sections: [])
            SidebarRows(model: model, document: { nil }).show(fixture.sections())
            let shown = Self.activity(model.sections)
            #expect(shown["working"] == .working)
            #expect(shown["waiting"] == .waiting)
            #expect(shown["failed"] == .error)
            #expect(shown["idle"] == .idle)
        }
    }

    @Test func toggleOffLeavesRowsAsTheyWere() throws {
        let fixture = try Fixture()
        Self.withLaneStatus(false) {
            let shown = Self.activity(fixture.sections())
            #expect(shown.count == 4)
            #expect(shown.values.allSatisfy { $0 == .idle }, "no turn state reached the rows, and lanes are not read")
        }
    }

    @Test func aLaneChangeMapsItsRowAgain() throws {
        let fixture = try Fixture()
        try Self.withLaneStatus(true) {
            final class Pending { var work: [@MainActor @Sendable () -> Void] = [] }
            let pending = Pending()
            let feed = SidebarRowFeed(schedule: { pending.work.append($0) })
            let model = SidebarModel(sections: [])
            let rows = SidebarRows(model: model, document: { nil })
            feed.onChange = { rows.patch($0) }
            feed.beginPass(inputs: 0)
            rows.show(feed.fill(fixture.sections(feed.rowSource)))
            #expect(Self.activity(model.sections)["idle"] == .idle)

            fixture.lanes.lanes["s-idle"] = try Self.lane("s-idle", "failed")
            #expect(!pending.work.isEmpty, "the lane change marks the row that read it")
            pending.work.forEach { $0() }
            #expect(Self.activity(model.sections)["idle"] == .error)
            #expect(Self.activity(model.sections)["working"] == .working)
        }
    }

    @Test func aPurgedSessionStopsKeepingItsWorkspaceRow() throws {
        let fixture = try Fixture()
        fixture.lanes.live = true
        let filter: (WorkspaceModel) -> Bool = { fixture.lanes.keepsWorkspace($0, turns: fixture.turns) }
        #expect(Self.activity(fixture.sections(workspaceFilter: filter)).count == 4)

        fixture.lanes.set("s-idle", nil) // its `session_changed`: purged
        let shown = Self.activity(fixture.sections(workspaceFilter: filter))
        #expect(shown["idle"] == nil, "a purged acpmux session does not linger as a row")
        #expect(shown.count == 3)
    }

    /// Leo 2026-11-05 (ask-71821f1cda): "randomly there's these workspaces that appear and disappear". A chat whose acpmux
    /// session is gone leaves its workspace in the daemon tree, hidden while the watch is live. When the watch dropped (an
    /// acpmux restart, sleep, a socket blip) the filter kept every row until the next page, so every such workspace showed
    /// for the gap and vanished again. Through a gap the rows the watch last showed stay, and the gone ones stay hidden.
    @Test func aGoneSessionStaysHiddenWhileTheWatchReconnects() throws {
        let fixture = try Fixture()
        fixture.lanes.live = true
        let filter: (WorkspaceModel) -> Bool = { fixture.lanes.keepsWorkspace($0, turns: fixture.turns) }
        fixture.lanes.set("s-idle", nil)
        #expect(Self.activity(fixture.sections(workspaceFilter: filter)).count == 3)

        // The watch closes (`AgentTurnStateFeed.lost`): not live, no lanes until it reconnects.
        fixture.lanes.live = false
        fixture.lanes.lanes = [:]
        let gap = Self.activity(fixture.sections(workspaceFilter: filter))
        #expect(gap["idle"] == nil, "the gone session's workspace showed again while the watch was down")
        #expect(Set(gap.keys) == ["working", "waiting", "failed"], "the live work stays through the gap")

        // The next complete page: the same rows.
        for (session, state) in [("s-working", "working"), ("s-waiting", "input"), ("s-failed", "failed")] {
            fixture.lanes.lanes[session] = try Self.lane(session, state)
        }
        fixture.lanes.live = true
        #expect(Set(Self.activity(fixture.sections(workspaceFilter: filter)).keys) == ["working", "waiting", "failed"])
    }

    /// Leo 2026-11-30: "sometimes this entire workspace just seems to disappear from teh sidebar and i have to right
    /// click the back button in order to get to you guysx again and only then does the row appear on teh sidebar". The
    /// filter read a session missing from the watch as gone: after a reconnect (an acpmux restart, sleep, a socket
    /// blip) or a resync, a page that did not list the chat yet (acpmux still reloading it) hid its workspace, and a
    /// chat started during the gap was hidden too, until something touched the session again (opening the chat).
    /// Only a session whose end the watch reported hides a row now.
    @Test func aChatMissingFromAReconnectPageKeepsItsWorkspaceRow() throws {
        let fixture = try Fixture()
        fixture.lanes.live = true
        let filter: (WorkspaceModel) -> Bool = { fixture.lanes.keepsWorkspace($0, turns: fixture.turns) }
        #expect(Self.activity(fixture.sections(workspaceFilter: filter)).count == 4)

        // The watch closes, and a chat starts while it is down.
        fixture.lanes.live = false
        fixture.lanes.lanes = [:]
        let started = Self.workspace(5, "started", session: "s-started", harness: "claude")
        let tree = fixture.store.workspaces.count
        fixture.store.apply(snapshot: DaemonTree(workspaces: (1...4).map { id in
            Self.workspace(UInt64(id), ["working", "waiting", "failed", "idle"][id - 1],
                           session: ["s-working", "s-waiting", "s-failed", "s-idle"][id - 1],
                           harness: ["claude", "codex", "opencode", "gemini"][id - 1])
        } + [started]))
        #expect(fixture.store.workspaces.count == tree + 1)
        #expect(Self.activity(fixture.sections(workspaceFilter: filter))["started"] != nil,
                "a chat that started while the watch was down vanished from the sidebar")

        // The reconnect's first page lists only some chats: acpmux is still reloading the rest.
        for (session, state) in [("s-working", "working"), ("s-waiting", "input")] {
            fixture.lanes.lanes[session] = try Self.lane(session, state)
        }
        fixture.lanes.live = true
        let shown = Self.activity(fixture.sections(workspaceFilter: filter))
        #expect(Set(shown.keys) == ["working", "waiting", "failed", "idle", "started"],
                "a chat the page did not list yet dropped its workspace row")

        // Its end, reported: now it goes.
        fixture.lanes.lanes["s-idle"] = try Self.lane("s-idle", "idle")
        fixture.lanes.set("s-idle", nil)
        #expect(Self.activity(fixture.sections(workspaceFilter: filter))["idle"] == nil)
    }

    @Test func aStaleAgentTabDoesNotDropAWorkspaceWithOtherContent() throws {
        let fixture = try Fixture()
        fixture.lanes.live = true
        let mixed = Self.workspaceWithTerminal(5, "mixed", session: "s-mixed", harness: "codex")
        fixture.store.apply(snapshot: DaemonTree(workspaces: [mixed]))
        let workspace = try #require(fixture.store.workspaces.first)
        fixture.lanes.set("s-mixed", nil)
        #expect(fixture.lanes.keepsWorkspace(workspace, turns: fixture.turns))

        var unbound = Self.workspace(6, "unbound", session: "s-unused", harness: "codex")
        unbound.screens[0].panes[0].tabs[0].conversation = ConversationTabRef(
            agentSession: AgentSessionRef(host: Self.host, session: nil, harness: "codex"))
        fixture.store.apply(snapshot: DaemonTree(workspaces: [unbound]))
        let unboundWorkspace = try #require(fixture.store.workspaces.first)
        #expect(fixture.lanes.keepsWorkspace(unboundWorkspace, turns: fixture.turns))
    }

    /// cmux#48434: "just because one of them is red and open but something else is running means that this shouldnt
    /// be red again". A workspace with a failed chat and another chat that runs, waits on the person, or finished after
    /// the failure does not read red; a failure with nothing after it still does.
    @Test func aFailureAnotherChatWentOnPastDoesNotMarkTheWorkspaceRed() throws {
        func lane(_ session: String, _ state: String, at seconds: Double) throws -> AgentActivityLane {
            try #require(AgentActivityLane.of(summary: ["sessionId": session, "name": session,
                                                        "lane": ["state": state, "since": seconds * 1000]]))
        }
        let store = DaemonStore(), turns = AgentTurnStateStore(), lanes = AgentLaneStore()
        var workspace = Self.workspace(1, "two chats", session: "s-failed", harness: "codex")
        var second = TabSnapshot(surface: SurfaceID(rawValue: 101), kind: .conversation, cwd: nil)
        second.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: "s-other", harness: "codex"))
        workspace.screens[0].panes[0].tabs.append(second)
        store.apply(snapshot: DaemonTree(workspaces: [workspace]))
        turns.localHost = Self.host
        func shown() -> StatusIndicatorState? {
            Self.activity(SidebarMapping.shared.sections(store.sidebarSections, machine: SidebarMachine(id: .local, name: "This Mac", kind: .local),
                                                         rowSource: SidebarLaneStatus.applying(nil, lanes: lanes, turns: turns),
                                                         workspaceFilter: { _ in true }))["two chats"]
        }
        try Self.withLaneStatus(true) {
            lanes.lanes["s-failed"] = try lane("s-failed", "failed", at: 100)
            lanes.lanes["s-other"] = try lane("s-other", "working", at: 200)
            #expect(shown() == .working, "a running chat beside a failed one is not red")
            lanes.lanes["s-other"] = try lane("s-other", "input", at: 200)
            #expect(shown() == .waiting)
            lanes.lanes["s-other"] = try lane("s-other", "idle", at: 300)
            #expect(shown() != .error, "a chat that finished after the failure went on past it")
            lanes.lanes["s-other"] = try lane("s-other", "idle", at: 50)
            #expect(shown() == .error, "a chat that came to rest before the failure did not")
            lanes.lanes["s-other"] = try lane("s-other", "failed", at: 300)
            #expect(shown() == .error, "two failures are still red")
        }
        #expect(SidebarLaneStatus.withoutSupersededFailures([try lane("solo", "failed", at: 1)]).count == 1)
    }

    /// cmux#48434 (Greptile, PR 48464): the workspace's mark merges each chat's own turn state (StatusMapping) before
    /// the lanes; a failed chat's turn there must not keep the row red once another chat went on past it.
    @Test func theWorkspaceMergeLeavesOutAFailureAnotherChatWentOnPast() throws {
        let store = DaemonStore(), turns = AgentTurnStateStore()
        var workspace = Self.workspace(1, "two chats", session: "s-failed", harness: "codex")
        var second = TabSnapshot(surface: SurfaceID(rawValue: 101), kind: .conversation, cwd: nil)
        second.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: "s-other", harness: "codex"))
        workspace.screens[0].panes[0].tabs.append(second)
        store.apply(snapshot: DaemonTree(workspaces: [workspace]))
        turns.localHost = Self.host
        let tabs = try #require(store.workspaces.first).screens.flatMap(\.panes).flatMap(\.tabs)
        let mapping = StatusMapping(turns: turns)
        func set(_ session: String, _ state: AgentTurnState?, since: UInt64) {
            var detail = AgentChatDetail()
            detail.laneSinceMs = since
            turns.apply(session: session, state: state, lastMessage: nil, muted: false, title: nil, detail: detail)
        }
        set("s-failed", .failed, since: 100_000)
        set("s-other", .working, since: 200_000)
        #expect(mapping.summary(tabs: tabs).state == .working, "a running chat beside a failed one is not red")
        #expect(mapping.summaries(tabs: tabs).workspace.state == .working)
        set("s-other", nil, since: 300_000)
        #expect(mapping.summary(tabs: tabs).state != .error, "a chat that finished after the failure went on past it")
        set("s-other", nil, since: 50_000)
        #expect(mapping.summary(tabs: tabs).state == .error, "a chat that came to rest before the failure did not")
        set("s-other", .failed, since: 300_000)
        #expect(mapping.summary(tabs: tabs).state == .error, "two failures are still red")
    }

    /// A superseded failure still says its failing checks (Red CI); only its turn failure goes (Greptile, PR 48464).
    @Test func aSupersededFailureKeepsItsRedCI() throws {
        let failed = try Self.lane("s-failed", "failed")
        let marks = AgentPriorityMarks.State()
        #expect(SidebarLaneStatus.chip([failed], marks: marks, failingChecks: { _ in true }, superseded: ["s-failed"]) == .ciFailing)
        #expect(SidebarLaneStatus.chip([failed], marks: marks, failingChecks: { _ in false }, superseded: ["s-failed"]) == nil)
    }
}

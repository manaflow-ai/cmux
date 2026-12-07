@testable import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
import Foundation
import Testing

/// The turn store and the Cloud start titles name, from their own writes, exactly the chat (by its bare acpmux
/// session id) or the tab whose sidebar row may show something else, and nothing for a write that changes nothing.
/// A record's row facts report their own change, so no write path of the store can leave a row as it was.
@MainActor @Suite struct TurnStateRowChangesTests {
    static func store(_ log: BridgeRowLog) -> AgentTurnStateStore { AgentTurnStateStore(rows: log.rows) }

    static func apply(_ turns: AgentTurnStateStore, _ session: String, state: AgentTurnState? = nil, message: String? = nil, muted: Bool = false,
                      title: String? = nil, detail: AgentChatDetail? = nil, source: String = AgentTurnStateStore.localSource) {
        turns.apply(session: session, state: state, lastMessage: message, muted: muted, title: title, detail: detail, recordsTimeline: false,
                    source: source)
    }

    @Test func aTurnStateNamesItsSessionAndTheSameStateNothing() {
        let log = BridgeRowLog(), turns = Self.store(log)
        turns.setState(.working, session: "s1")
        #expect(log.reports == 1, "the record made and its state are one write")
        #expect(log.take() == ["ws:session:s1"])
        turns.setState(.working, session: "s1")
        #expect(log.take() == [])
        turns.setState(nil, session: "s1")
        #expect(log.take() == ["ws:session:s1"])
    }

    /// One push writes several facts of one chat: its session is named once, in one report.
    @Test func aPushNamesItsSessionOnceAndTheSamePushNothing() {
        let log = BridgeRowLog(), turns = Self.store(log)
        Self.apply(turns, "s1", state: .working, message: "hello", title: "A chat", detail: AgentChatDetail(model: "m"))
        #expect(log.reports == 1)
        #expect(log.take() == ["ws:session:s1"])
        Self.apply(turns, "s1", state: .working, message: "hello", title: "A chat", detail: AgentChatDetail(model: "m"))
        #expect(log.reports == 0)
        #expect(log.take() == [])
        // Another chat's push is not this chat's row.
        Self.apply(turns, "s2", state: .needsInput)
        #expect(log.take() == ["ws:session:s2"])
    }

    @Test(arguments: ["message", "title", "generatedTitle", "sessionName", "identity", "detail", "state"])
    func eachFactARowShowsNamesItsSession(fact: String) {
        let log = BridgeRowLog(), turns = Self.store(log)
        Self.apply(turns, "s1")
        _ = log.take()
        turns.apply(session: "s1", sessionName: fact == "sessionName" ? "named" : nil, state: fact == "state" ? .failed : nil,
                    lastMessage: fact == "message" ? "step" : nil, muted: false, title: fact == "title" ? "A title" : nil,
                    generatedTitle: fact == "generatedTitle" ? "A real title" : nil,
                    identity: fact == "identity" ? AgentSessionIdentity(displayName: "Ada") : nil,
                    detail: fact == "detail" ? AgentChatDetail(model: "m") : nil, recordsTimeline: false)
        #expect(log.take() == ["ws:session:s1"], "\(fact) changed and its chat's row was not named")
    }

    /// What no row reads names nothing: the muted mark (the chat's menu) and a peer's row (the pane's ring).
    @Test func aFactNoRowShowsNamesNothing() {
        let log = BridgeRowLog(), turns = Self.store(log)
        Self.apply(turns, "s1", title: "A chat")
        _ = log.take()
        Self.apply(turns, "s1", muted: true, title: "A chat")
        #expect(log.take() == [])
        turns.apply(session: "s1", state: nil, lastMessage: nil, muted: true, title: "A chat", detail: nil, recordsTimeline: false,
                    peer: AgentPeerRow(name: "vm", stale: false, state: .working))
        #expect(log.take() == [])
        #expect(turns.peerRows("s1")["vm"]?.state == .working)
    }

    @Test func aRecordMadeOrDroppedNamesItsSession() {
        let log = BridgeRowLog(), turns = Self.store(log)
        // A record made with no row fact yet: a row that read the defaults reads this record from now.
        turns.setStartedBy("parent", session: "child")
        #expect(log.take() == ["ws:session:child"])
        turns.setStartedBy("parent", session: "child")
        #expect(log.take() == [])
        Self.apply(turns, "s1", state: .working, message: "hello", title: "A chat")
        _ = log.take()
        turns.sessionEnded("s1")
        #expect(log.reports == 1)
        #expect(log.take() == ["ws:session:s1"])
        turns.sessionEnded("s1")
        #expect(log.take() == [])
        #expect(turns.recordCount == 1)
    }

    /// A page of the watch names the sessions it changed, in one report: not the ones it lists unchanged.
    @Test func aPageNamesOnlyTheSessionsItChanged() {
        let log = BridgeRowLog(), turns = Self.store(log)
        let titles = Dictionary(uniqueKeysWithValues: (0..<50).map { ("s\($0)", "chat \($0)") })
        turns.replace(states: AgentTurnStates(), lastMessages: [:], muted: [], titles: titles, details: [:])
        #expect(log.reports == 1)
        #expect(log.take().count == 50)
        var next = titles
        next["s7"] = "renamed"
        next["s9"] = nil
        turns.replace(states: AgentTurnStates(), lastMessages: ["s3": "new message"], muted: ["s4"], titles: next, details: [:])
        #expect(log.reports == 1)
        #expect(log.take() == ["ws:session:s3", "ws:session:s7", "ws:session:s9"], "s4 only changed its muted mark")
        turns.replace(states: AgentTurnStates(), lastMessages: ["s3": "new message"], muted: ["s4"], titles: next, details: [:])
        #expect(log.reports == 0)
        #expect(log.take() == [])
    }

    @Test func aUsageReadAndAClosedWatchNameOnlyWhatTheyChange() {
        let log = BridgeRowLog(), turns = Self.store(log)
        Self.apply(turns, "s1", state: .working, message: "hello", title: "A chat")
        Self.apply(turns, "s2", title: "An idle chat")
        _ = log.take()
        var usage = AgentChatDetail()
        usage.contextTokens = 1200
        turns.applyUsage(["s1": usage, "unknown": usage])
        #expect(log.take() == ["ws:session:s1"], "a session the store does not hold is skipped")
        turns.applyUsage(["s1": usage])
        #expect(log.take() == [])
        // The watch closed: the live facts go, of the chat that had some; the idle chat's title stays.
        turns.clearLive()
        #expect(log.reports == 1)
        #expect(log.take() == ["ws:session:s1"])
        turns.clearLive()
        #expect(log.take() == [])
    }

    /// A chat of another machine is named by its bare session id, as this Mac's are.
    @Test func aRemoteChatsNoteNamesItsSession() {
        let log = BridgeRowLog(), turns = Self.store(log)
        turns.localHost = "install:this-mac"
        _ = log.take()
        let host = "install:cloud-vm", wire = AgentTurnStateStore.wireKey
        turns.noteRemote(["sessionId": "acp_cloud", "title": "Cloud chat", wire: "w1", "indicator": "working"], host: host, machine: "vm")
        #expect(log.reports == 1)
        #expect(log.take() == ["ws:session:acp_cloud"])
        turns.noteRemote(["sessionId": "acp_cloud", "title": "Cloud chat", wire: "w1", "indicator": "working"], host: host, machine: "vm")
        #expect(log.take() == [])
        turns.noteRemote(["sessionId": "acp_cloud", "title": "Renamed", wire: "w1", "indicator": "working"], host: host, machine: "vm")
        #expect(log.take() == ["ws:session:acp_cloud"])
        // The last wire detached: the spinner goes.
        turns.noteRemote(["sessionId": "acp_cloud", wire: "w1", AgentTurnStateStore.detachedKey: true], host: host, machine: "vm")
        #expect(log.take() == ["ws:session:acp_cloud"])
        turns.noteRemote(["sessionId": "acp_cloud", wire: "w1", AgentTurnStateStore.detachedKey: true], host: host, machine: "vm")
        #expect(log.take() == [])
        // A second machine claims the host: its names are dropped, and the chat reads unnamed.
        turns.noteRemote(["sessionId": "acp_other", "title": "Imposter"], host: host, machine: "other")
        #expect(log.reports == 1)
        #expect(log.take() == ["ws:session:acp_cloud"])
        #expect(turns.remoteRecordCount == 0)
        #expect(log.alls == [])
    }

    /// Which host's chats read their facts here is a fact of every chat row: all rows, once per change.
    @Test func aHostChangeNamesEveryRowOnce() {
        let log = BridgeRowLog(), turns = Self.store(log)
        turns.localHost = "install:this-mac"
        #expect(log.alls == ["AgentTurnStateStore.hosts"])
        _ = log.take()
        turns.localHost = "install:this-mac"
        turns.mirroredHosts = []
        #expect(log.alls == [])
        turns.mirroredHosts.insert("chief:1")
        #expect(log.alls == ["AgentTurnStateStore.hosts"])
        _ = log.take()
        turns.mirroredHosts.insert("chief:1")
        #expect(log.alls == [])
        #expect(log.take() == [])
    }

    /// The app's store is made before the app: the app sets its `rows`, and writes report there from then.
    @Test func aStoreReportsToTheRowsItIsGivenLater() {
        let first = BridgeRowLog(), later = BridgeRowLog(), turns = Self.store(first)
        turns.rows = later.rows
        Self.apply(turns, "s1", title: "A chat")
        #expect(first.take() == [])
        #expect(later.take() == ["ws:session:s1"])
    }

    // MARK: AgentCloudStartTitles

    static func tab(_ store: DaemonStore, surface: UInt64 = 1, resource: String? = nil) throws -> TabModel {
        var page = TabSnapshot(surface: SurfaceID(rawValue: surface), kind: .conversation, title: "about:blank", url: "about:blank")
        page.tabResourceID = resource.map { ResourceID(rawValue: $0) }
        page.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:cloud-start-rows", session: nil, harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 6, key: nil, name: "workspace-6", screens: [screen])]))
        return try #require(store.workspaces.first?.screens.first?.panes.first?.tabs.first)
    }

    @Test func aStartsTitleNamesItsTabFromTheSendToTheEnd() throws {
        let log = BridgeRowLog(), titles = AgentCloudStartTitles(rows: log.rows)
        let page = try Self.tab(DaemonStore())
        titles.begin(page, task: "Fix the flaky login test", untitled: "Agent")
        #expect(log.take() == ["ws:tab:\(page.id)"])
        titles.begin(page, task: "Fix the flaky login test", untitled: "Agent")
        #expect(log.take() == [], "the same title again named its row")
        titles.sending(page) // the cloud mark is the tab strip's: no row draws it
        titles.beginWorkspace("ws-cloud")
        #expect(log.take() == [])
        titles.end(page)
        #expect(log.take() == ["ws:tab:\(page.id)"])
        titles.end(page)
        #expect(log.take() == [])
    }

    @Test func aChatShownInPlaceNamesItsTabOnceAndKeepsItsTitle() throws {
        let log = BridgeRowLog(), titles = AgentCloudStartTitles(rows: log.rows)
        let page = try Self.tab(DaemonStore())
        titles.begin(page, task: "Fix the flaky login test", untitled: "Agent")
        _ = log.take()
        titles.opened(page)
        #expect(titles.inPlaceTitle(of: page) == "Fix the flaky login test")
        #expect(log.take() == ["ws:tab:\(page.id)"])
        titles.opened(page)
        #expect(log.take() == [])
        titles.end(page) // it keeps the title for its chat
        #expect(log.take() == [])
    }

    @Test func aHandedTitleNamesTheOpenedChatsTab() throws {
        let log = BridgeRowLog(), titles = AgentCloudStartTitles(rows: log.rows)
        let page = try Self.tab(DaemonStore()), chat = try Self.tab(DaemonStore(), surface: 9, resource: "tab_0a1b")
        titles.hand(from: page, to: chat) // no start: nothing to hand
        #expect(log.take() == [])
        titles.begin(page, task: "Fix the flaky login test", untitled: "Agent")
        _ = log.take()
        titles.hand(from: page, to: chat)
        #expect(titles.title(of: chat) == "Fix the flaky login test")
        #expect(log.take() == ["ws:tab:\(chat.id)"], "the origin keeps its title: only the opened chat's tab changed")
        titles.hand(from: page, to: chat)
        #expect(log.take() == [])
    }
}

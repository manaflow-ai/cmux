import CmuxNextAgentPane
@testable import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
import Testing

/// cmux#66240 (Austin, NIGHTLY): a chat read "Working for 1m 14s" with four background commands running, and another
/// "Working for 12s" over a running `git fetch`, yet their workspace rows drew no spinner while other rows did. The
/// row's spinner reads one fact, the chat's acpmux turn state (pushed by the watch, or for a Cloud chat by its page's
/// wire), and #48270's seen filter hid that fact once the person had looked at the workspace: the report of a running
/// turn keeps one identity (`acp:<session>`, no update time) for that turn and every later one, so a look hid the
/// spinner of every turn the chat ran after. The spinner now shows exactly while a turn runs, whatever was seen.
@MainActor @Suite struct SidebarSpinnerAccuracyTests {
    static let localHost = "install:this-mac", cloudHost = "install:cloud-vm", workspaceID = "ws-spin"

    struct Fixture {
        let turns: AgentTurnStateStore
        let mapping: StatusMapping
        let tabs: [TabModel]

        /// Whether the workspace row draws its spinner (`SidebarWorkspace.agentWorking`, `SidebarMapping.faceRow`).
        var spins: Bool { mapping.summaries(tabs: tabs, workspaceID: SidebarSpinnerAccuracyTests.workspaceID).working }
        /// A look at the workspace (focus, a click, opening it: `NotificationCenterService.interacted`).
        func look() { mapping.markSeen(tabs: tabs, status: nil, workspaceID: SidebarSpinnerAccuracyTests.workspaceID) }
    }

    /// One workspace whose one tab is an agent chat of `host` on session `session`.
    static func fixture(host: String = localHost, session: String = "acp_1") throws -> Fixture {
        let turns = AgentTurnStateStore()
        turns.localHost = localHost
        let store = DaemonStore()
        var tab = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, title: "about:blank", url: "about:blank")
        tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: session, harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [tab])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 7, key: nil, name: "spin", screens: [screen])]))
        let tabs = try #require(store.workspaces.first).screens.flatMap(\.panes).flatMap(\.tabs)
        let mapping = StatusMapping(turns: turns, seen: ProgramStatusSeenStore(), statusSeen: SidebarStatusSeenStore())
        return Fixture(turns: turns, mapping: mapping, tabs: tabs)
    }

    /// The reported repro: the person looks at the working chat's workspace, then moves on; the turn still runs.
    @Test func aLookDuringARunningTurnKeepsItsSpinner() throws {
        let fixture = try Self.fixture()
        fixture.turns.setState(.working, session: "acp_1")
        #expect(fixture.spins)
        fixture.look()
        #expect(fixture.spins, "a look hid the running turn's spinner (cmux#48270)")
    }

    /// A message sent mid-turn (a steer, or one queued behind the turn) keeps one running turn: the spinner stays,
    /// before and after a look, and goes only when acpmux says the turn ended.
    @Test func aMidTurnSteerKeepsTheSpinnerUntilTheTurnEnds() throws {
        let fixture = try Self.fixture()
        fixture.turns.setState(.working, session: "acp_1")
        fixture.look()
        // acpmux may briefly read the steered turn's end and the next start back to back.
        fixture.turns.setState(nil, session: "acp_1")
        fixture.turns.setState(.working, session: "acp_1")
        #expect(fixture.spins)
        fixture.look()
        #expect(fixture.spins)
        fixture.turns.setState(nil, session: "acp_1")
        #expect(!fixture.spins)
    }

    /// Back-to-back turns: each new turn's report is identical to the last one's, so a look at an earlier turn must
    /// never hide a later one.
    @Test func backToBackTurnsEachSpin() throws {
        let fixture = try Self.fixture()
        for _ in 0..<3 {
            fixture.turns.setState(.working, session: "acp_1")
            #expect(fixture.spins)
            fixture.look()
            #expect(fixture.spins)
            fixture.turns.setState(.done, session: "acp_1")
            #expect(!fixture.spins)
            fixture.look()
        }
    }

    /// A turn with background commands (and subagents) running still spins after a look; once acpmux ends the turn the
    /// spinner goes even while a command it started runs on: the row spins only while a turn runs.
    @Test func aTurnWithBackgroundCommandsSpins() throws {
        let fixture = try Self.fixture()
        fixture.turns.setState(.working, session: "acp_1")
        fixture.turns.apply(session: "acp_1", state: .working, lastMessage: nil, muted: false, title: nil,
                            detail: AgentChatDetail(subagentsRunning: 1, commandsRunning: 4))
        fixture.look()
        #expect(fixture.spins)
        fixture.turns.setState(nil, session: "acp_1")
        #expect(!fixture.spins)
    }

    /// A Cloud chat: this Mac's watch never lists it, so its row read no turn state at all and never spun. Its page's
    /// wire now hands on the chat's `indicator`, and the row spins from it exactly as a local chat's does, until the
    /// turn ends or the last wire detaches (a dropped link never leaves a spinner behind).
    @Test func aCloudChatSpinsFromItsPagesWire() throws {
        let fixture = try Self.fixture(host: Self.cloudHost, session: "acp_cloud")
        let note = { (indicator: String, wire: String) in
            fixture.turns.noteRemote(["sessionId": "acp_cloud", "title": "Cloud chat", RemoteWire.key: wire, "indicator": indicator],
                                     host: Self.cloudHost, machine: "vm")
        }
        #expect(!fixture.spins)
        note("working", "w1")
        #expect(fixture.spins)
        fixture.look()
        #expect(fixture.spins)
        note("idle", "w1")
        #expect(!fixture.spins)
        // A second turn, with two panes showing the chat: one detaching keeps the other's state.
        note("working", "w1")
        note("working", "w2")
        fixture.turns.noteRemote(["sessionId": "acp_cloud", RemoteWire.key: "w1", RemoteWire.detached: true], host: Self.cloudHost, machine: "vm")
        #expect(fixture.spins)
        #expect(fixture.turns.title(for: AgentSessionRef(host: Self.cloudHost, session: "acp_cloud")) == "Cloud chat", "a detach writes no names")
        // Another machine cannot clear it; the last wire's detach does.
        fixture.turns.noteRemote(["sessionId": "acp_cloud", RemoteWire.key: "w2", RemoteWire.detached: true], host: Self.cloudHost, machine: "other")
        #expect(fixture.spins)
        fixture.turns.noteRemote(["sessionId": "acp_cloud", RemoteWire.key: "w2", RemoteWire.detached: true], host: Self.cloudHost, machine: "vm")
        #expect(!fixture.spins)
    }

    /// cmux#74413 (Austin, NIGHTLY): a Cloud chat finished in a workspace he was not looking at; its dot showed, then went
    /// though he never opened it. The chat's hidden page is given back seconds after the chat goes idle (HiddenChatPages),
    /// and its wire's detach cleared the chat's state, the unseen finish with it. Only a running turn goes with the last
    /// wire; the finish stays until a wire says the person saw it.
    @Test func anUnseenCloudFinishKeepsItsDotWhenThePageGoes() throws {
        let fixture = try Self.fixture(host: Self.cloudHost, session: "acp_cloud")
        let ref = AgentSessionRef(host: Self.cloudHost, session: "acp_cloud")
        let note = { (indicator: String, unread: Bool, wire: String) in
            fixture.turns.noteRemote(["sessionId": "acp_cloud", RemoteWire.key: wire, "indicator": indicator, "unread": unread],
                                     host: Self.cloudHost, machine: "vm")
        }
        let detach = { (wire: String) in
            fixture.turns.noteRemote(["sessionId": "acp_cloud", RemoteWire.key: wire, RemoteWire.detached: true], host: Self.cloudHost, machine: "vm")
        }
        note("working", false, "w1")
        note("done", true, "w1")
        #expect(fixture.turns.state(for: ref) == .done)
        detach("w1")
        #expect(fixture.turns.state(for: ref) == .done, "the page going wiped the unseen finish's dot")
        // The person opens the chat: its new page's wire reads it seen, and the dot goes.
        note("done", false, "w2")
        #expect(fixture.turns.state(for: ref) == nil)
        // A wait on the person stays too; a running turn does not (no spinner outlives its link).
        note("input", false, "w2")
        detach("w2")
        #expect(fixture.turns.state(for: ref) == .needsInput)
        note("working", false, "w3")
        detach("w3")
        #expect(fixture.turns.state(for: ref) == nil)
    }

    /// A remote summary's indicator is untrusted: only acpmux's own words read as a state.
    @Test func anUnknownRemoteIndicatorIsNoState() throws {
        let fixture = try Self.fixture(host: Self.cloudHost, session: "acp_cloud")
        fixture.turns.noteRemote(["sessionId": "acp_cloud", RemoteWire.key: "w1", "indicator": "workingX"], host: Self.cloudHost, machine: "vm")
        #expect(fixture.turns.state(for: AgentSessionRef(host: Self.cloudHost, session: "acp_cloud")) == nil)
        fixture.turns.noteRemote(["sessionId": "acp_cloud", RemoteWire.key: "w1", "indicator": "input"], host: Self.cloudHost, machine: "vm")
        #expect(fixture.turns.state(for: AgentSessionRef(host: Self.cloudHost, session: "acp_cloud")) == .needsInput)
    }

    /// The wire and the store agree on the note's local keys (two modules; neither imports the other).
    @Test func theWireAndTheStoreShareTheirNoteKeys() {
        #expect(RemoteAcpmuxWire.wireKey == AgentTurnStateStore.wireKey)
        #expect(RemoteAcpmuxWire.detachedKey == AgentTurnStateStore.detachedKey)
    }

    enum RemoteWire {
        static let key = AgentTurnStateStore.wireKey, detached = AgentTurnStateStore.detachedKey
    }
}

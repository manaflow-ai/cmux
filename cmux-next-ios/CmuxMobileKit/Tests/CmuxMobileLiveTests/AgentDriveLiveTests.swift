import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// iPhone Use on the phone: the Mac's live agent presence (`agent-presence-changed`, activity
/// `phone_use`) marks the workspace whose agent drives an iPhone or simulator, the chat's drive can be
/// stopped from the phone (its turn's `session/cancel`), and an activity this phone does not know never
/// breaks the event stream.
@Suite struct AgentDriveLiveTests {
    private static func line(_ text: String) -> Data { Data(text.utf8) }

    @Test func presenceActivitiesMapToDrives() {
        #expect(AgentDrive.Kind(activity: "phone_use") == .phone)
        #expect(AgentDrive.Kind(activity: "computer_use") == .screen)
        #expect(AgentDrive.Kind(activity: "browsing") == .browser)
        for quiet in ["thinking", "editing", "reading", "running", "waiting", "teleporting", ""] {
            #expect(AgentDrive.Kind(activity: quiet) == nil, "\(quiet) drives nothing")
        }
        #expect(AgentDrive.Kind(activity: nil) == nil)
    }

    @Test func presenceEventsParseAndUnknownValuesNeverFail() {
        #expect(DaemonEvent.parse(Self.line(#"{"event":"agent-presence-changed","surface":4,"activity":"phone_use","agent":"claude","tool":"mcp__cmux__ip_tap"}"#))
            == .agentPresence(surface: 4, drive: AgentDrive.Report(kind: .phone, agent: "claude")))
        // Cleared (turn end), quieter work, and a newer Mac's activity: no drive, still a presence event.
        #expect(DaemonEvent.parse(Self.line(#"{"event":"agent-presence-changed","surface":4,"activity":null,"agent":null}"#))
            == .agentPresence(surface: 4, drive: nil))
        #expect(DaemonEvent.parse(Self.line(#"{"event":"agent-presence-changed","surface":4,"activity":"editing"}"#))
            == .agentPresence(surface: 4, drive: nil))
        #expect(DaemonEvent.parse(Self.line(#"{"event":"agent-presence-changed","surface":4,"activity":"teleporting","extra":{"x":1}}"#))
            == .agentPresence(surface: 4, drive: nil))
        #expect(DaemonEvent.parse(Self.line(#"{"event":"agent-presence-changed","activity":"phone_use"}"#)) == .other)
    }

    @Test func aChatThatDrivesAPhoneCanBeStoppedAndATerminalAgentCannot() throws {
        let reply = Self.line("""
        {"ok":true,"data":{"workspaces":[
          {"id":1,"key":"ws-chat","title":"chat","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[
            {"surface":1,"kind":"conversation","title":"Chat","conversation":{"agent_session":{"session":"sess-1","harness":"claude"}}}
          ]}]}]},
          {"id":2,"key":"ws-term","title":"term","screens":[{"id":2,"active":true,"active_pane":2,"panes":[{"id":2,"active_tab":0,"tabs":[
            {"surface":2,"kind":"pty","title":"claude"}
          ]}]}]},
          {"id":3,"key":"ws-quiet","title":"quiet","screens":[{"id":3,"active":true,"active_pane":3,"panes":[{"id":3,"active_tab":0,"tabs":[
            {"surface":3,"kind":"pty","title":"zsh"}
          ]}]}]}
        ]}}
        """)
        var agents = AgentStates()
        agents.drives[1] = AgentDrive.Report(kind: .phone, agent: "claude")
        agents.drives[2] = AgentDrive.Report(kind: .phone, agent: "codex")
        let tree = try DaemonTree(reply: reply, macID: "mac", agents: agents)
        let chat = try #require(tree.workspaces.first { $0.id == "ws-chat" })
        let drive = try #require(chat.phoneDrive)
        #expect(drive == AgentDrive(kind: .phone, tabID: "s1", harness: "claude", chatSession: "sess-1"))
        #expect(drive.canStop)
        #expect(drive.agentName == "Claude")
        let terminal = try #require(tree.workspaces.first { $0.id == "ws-term" }?.phoneDrive)
        #expect(terminal.tabID == "s2" && !terminal.canStop && terminal.agentName == "Codex")
        #expect(tree.workspaces.first { $0.id == "ws-quiet" }?.agentDrives.isEmpty == true)
    }

    @Test func aDriveIsNeverSaved() throws {
        var workspace = Workspace(id: "w", macID: "mac", title: "w", directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1))
        workspace.agentDrives = [AgentDrive(kind: .phone, tabID: "s1")]
        let copy = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(workspace))
        #expect(copy.agentDrives.isEmpty, "a relaunch never shows a drive that ended meanwhile")
    }

    #if os(iOS)
    /// End to end through the sync (iOS: the flood rig's fake Mac): a presence line marks the row, a cleared one unmarks it, and an
    /// unknown activity between them changes nothing else.
    @MainActor @Test(.timeLimit(.minutes(1))) func theSyncMarksAndClearsTheRowThatDrivesAPhone() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 3, rows: 3))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
        await sync.refresh()
        await sync.waitForUpdates()
        let tree = try #require(sync.tree)
        let workspace = try #require(tree.workspaces.first { $0.id == "rig-ws-2" })
        let tab = try #require(workspace.tabs.first).id
        let surface = try #require(tree.surfaces[tab])
        #expect(workspace.agentDrives.isEmpty)

        sync.receiveLine(Self.line(#"{"event":"agent-presence-changed","surface":\#(surface),"activity":"phone_use","agent":"claude"}"#))
        await sync.waitForUpdates()
        sync.flushPublication()
        let marked = try #require(sync.tree?.workspaces.first { $0.id == "rig-ws-2" })
        #expect(marked.phoneDrive?.tabID == tab)
        #expect(marked.phoneDrive?.harness == "claude")
        #expect(sync.tree?.workspaces.filter { !$0.agentDrives.isEmpty }.map(\.id) == ["rig-ws-2"])

        sync.receiveLine(Self.line(#"{"event":"agent-presence-changed","surface":\#(surface),"activity":"some_future_activity"}"#))
        await sync.waitForUpdates()
        sync.flushPublication()
        #expect(sync.tree?.workspaces.first { $0.id == "rig-ws-2" }?.agentDrives.isEmpty == true)

        sync.receiveLine(Self.line(#"{"event":"agent-presence-changed","surface":\#(surface),"activity":"phone_use","agent":"claude"}"#))
        sync.receiveLine(Self.line(#"{"event":"agent-presence-changed","surface":\#(surface),"activity":null,"agent":null}"#))
        await sync.waitForUpdates()
        sync.flushPublication()
        #expect(sync.tree?.workspaces.allSatisfy { $0.agentDrives.isEmpty } == true)
        await sync.unbind()
    }
    #endif
}

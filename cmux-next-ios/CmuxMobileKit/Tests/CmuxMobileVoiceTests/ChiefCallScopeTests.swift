import CmuxConversationCore
import CmuxMobileChief
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileVoice

/// A call is to the Chief the user called, and only it (Aziz 2026-11-05: "the chief I
/// called was only able to see the cloud chief"). Before the fix every call read, briefed
/// and sent to ``ChiefSources/primary``, the Cloud Chief once it answers.
@MainActor
@Suite struct ChiefCallScopeTests {
    static func chief(_ id: String, _ title: String) -> ChiefSession {
        ChiefSession(backend: ChiefOfflineBackend(), identity: ChiefIdentity(chiefID: id, title: title))
    }

    static func toolbox(_ chief: ChiefSession) -> ChiefCallToolbox {
        ChiefCallToolbox(chief: chief, store: AppStore(teams: [], activeTeamID: "", workspaces: [], feed: []), userName: nil)
    }

    @Test func theBriefingIsTheCalledChiefs() {
        let text = Self.toolbox(Self.chief("agent_atlas", "Atlas")).briefing().instructions(now: Date())
        #expect(text.contains("You are Atlas"))
        #expect(text.contains("This call is with Atlas only"))
    }

    /// The Cloud session is shared by the account's Cloud Chiefs: opening another one on Home
    /// switches it. The call stays the called Chief's and reads nothing after that.
    @Test func aCallReadsNothingOnceItsSessionShowsAnotherChief() {
        let cloud = Self.chief("agent_atlas", "Atlas")
        let toolbox = Self.toolbox(cloud)
        #expect(toolbox.isScoped)
        cloud.use(ChiefOfflineBackend(), identity: ChiefIdentity(chiefID: "agent_nova", title: "Nova"))
        #expect(!toolbox.isScoped)
        #expect(toolbox.readChiefMessages(count: 5).output.contains("chief_closed"))
        #expect(toolbox.chiefName == "Atlas")
    }

    /// Every Mac's Chief has the same id and the Mac Chief's session follows the Mac shown:
    /// a call to one Mac's Chief never reaches another Mac's.
    @Test func aCallToOneMacsChiefNeverReachesAnotherMacs() {
        let mac = Self.chief("agent_mux", "Chief")
        mac.macID = "mac-studio"
        let toolbox = Self.toolbox(mac)
        #expect(toolbox.isScoped)
        mac.macID = "mac-air"
        #expect(!toolbox.isScoped)
        #expect(toolbox.readChiefMessages(count: 5).output.contains("chief_closed"))
    }

    static func workspace(_ id: String, _ title: String, tabs: [WorkspaceTab] = []) -> Workspace {
        Workspace(id: id, macID: "mac", title: title, directory: "", tabs: tabs, lastActivityAt: Date(timeIntervalSince1970: 0))
    }

    @Test func openingAWorkspaceGoesToTheWaitingAgentAndNeverGuesses() {
        var asking = WorkspaceTab(id: "t2", kind: .agent, title: "Claude")
        asking.agentStatus = .waiting
        asking.waitingFor = .question
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [
            Self.workspace("w1", "api", tabs: [WorkspaceTab(id: "t1", kind: .terminal, title: "zsh"), asking]),
            Self.workspace("w2", "api gateway"), Self.workspace("w3", "web one"), Self.workspace("w4", "web two"),
        ], feed: [])
        var opened: [String] = []
        let toolbox = ChiefCallToolbox(chief: Self.chief("agent_mux", "Chief"), store: store, userName: nil, navigator: ChiefCallNavigator(
            openWorkspace: { opened.append("\($0.id)/\($1 ?? "-")") }, openScreen: { opened.append($0.rawValue) }))
        #expect(toolbox.openWorkspace(named: "API").activity != nil)
        #expect(toolbox.openWorkspace(named: "web").output.contains("several match"))
        #expect(toolbox.openWorkspace(named: "billing").output.contains("no such workspace"))
        _ = toolbox.openScreen(.settings)
        #expect(opened == ["w1/t2", "settings"])
    }
}

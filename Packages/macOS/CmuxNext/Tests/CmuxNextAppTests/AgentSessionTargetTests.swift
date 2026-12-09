@testable import CmuxNextApp
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import Testing

/// `cmux agent open <session> --host <peer>` (`agent.openSessionWorkspace`) and `cmux agent open-tab`: a peer's
/// name in `host`, or a `host/id` id, opens that machine's chat as a remote chat, decided by Rust
/// (`session_target`) before any workspace is made. Leo, 2026-12-08: "have me be able to see whichever sessions
/// are runnign what, evne if they're remote. our app should bea ble to handle the views".
@MainActor
struct AgentSessionTargetTests {
    static let lanes = [
        AgentActivityLane(id: "01a16a4d", name: "cmux34/cx3-s10-dots", title: "Dots", peer: "cmux34", parent: nil, state: .idle, since: nil, error: nil),
        AgentActivityLane(id: "01a256a9", name: "cmux21/feed-codex", title: "Feed", peer: "cmux21", parent: nil, state: .idle, since: nil, error: nil),
        AgentActivityLane(id: "local-1", name: "claude/cloud-demo", title: "Local", peer: nil, parent: nil, state: .idle, since: nil, error: nil,
                          agentSession: "harness-1", shortName: "cloud-demo"),
    ]

    static func store(live: Bool = true) -> AgentLaneStore {
        let store = AgentLaneStore()
        store.lanes = Dictionary(uniqueKeysWithValues: lanes.map { ($0.id, $0) })
        store.live = live
        return store
    }

    static func resolve(_ session: String, host: String?, store: AgentLaneStore = store()) throws(AgentSessionOpenRefusal) -> (session: String, host: String?) {
        try AgentSessionTarget.resolve(session, host: host, lanes: store, localHost: "this-mac", chiefHost: nil)
    }

    static func refusal(_ session: String, host: String?, store: AgentLaneStore = store()) -> String? {
        do {
            _ = try resolve(session, host: host, store: store)
            return nil
        } catch {
            return error.description
        }
    }

    @Test func aPeerNameInHostOpensThatPeersChatAsARemoteChat() throws {
        for session in ["01a16a4d", "cmux34/01a16a4d", "cx3-s10-dots"] {
            let target = try Self.resolve(session, host: "cmux34")
            #expect(target.session == "01a16a4d" && target.host == nil, "\(session)")
        }
    }

    @Test func aHostQualifiedIdOpensThatHostsChat() throws {
        let target = try Self.resolve("cmux34/01a16a4d", host: nil)
        #expect(target.session == "01a16a4d" && target.host == nil)
    }

    @Test func anIdAskedOnTheMachineItMovedFromOpensItsLiveCopy() throws {
        let target = try Self.resolve("01a256a9", host: "cmux34")
        #expect(target.session == "01a256a9" && target.host == nil)
    }

    @Test func aHostThatIsNoPeerIsRefusedNamingThePeers() {
        let refusal = Self.refusal("anything", host: "big-red")
        #expect(refusal?.contains("big-red") == true && refusal?.contains("cmux21, cmux34") == true, "\(refusal ?? "nil")")
    }

    @Test func anIdLiveOnTwoMachinesIsRefusedWithTheMachines() throws {
        let lanes = Self.lanes.map(\.targetLane) + [
            WorkspaceCreation.TargetLane(id: "01a16a4d", name: "cmux16/other", peer: "cmux16", agentSession: nil, shortName: nil),
        ]
        let facts = WorkspaceCreation.SessionTargetFacts(session: "01a16a4d", host: nil, localHost: "this-mac", chiefHost: nil,
                                                         lanesLive: true, lanes: lanes, peers: [])
        let target = try #require(AgentSessionTarget.target(facts), "the Rust library did not answer")
        guard case let .refused(refusal, _) = target else {
            Issue.record("not refused: \(target)")
            return
        }
        guard case let .ambiguousHosts(session, hosts) = refusal else {
            Issue.record("not ambiguous hosts: \(refusal)")
            return
        }
        #expect(session == "01a16a4d" && hosts == ["cmux16", "cmux34"])
        #expect(refusal.refusal.description.contains("cmux16, cmux34"))
        // Choosing a machine binds its copy by the qualified id, which this Mac's acpmux routes.
        let chosen = WorkspaceCreation.SessionTargetFacts(session: "01a16a4d", host: "cmux34", localHost: "this-mac", chiefHost: nil,
                                                          lanesLive: true, lanes: lanes, peers: [])
        let bound = try #require(AgentSessionTarget.target(chosen)).binding()
        #expect(bound.session == "cmux34/01a16a4d" && bound.host == nil)
    }

    @Test func thisMacsChatOpensByItsHarnessIdAndAChiefHostStays() throws {
        let local = try Self.resolve("harness-1", host: nil)
        #expect(local.session == "local-1" && local.host == nil)
        let chief = try Self.resolve("cloud-demo", host: "chief:0001")
        #expect(chief.session == "cloud-demo" && chief.host == "chief:0001")
    }

    @Test func beforeTheWatchIsLiveAPeerChatBindsByItsQualifiedId() throws {
        let down = AgentLaneStore()
        let target = try Self.resolve("01a99999", host: "cmux35", store: down)
        #expect(target.session == "cmux35/01a99999" && target.host == nil)
    }
}

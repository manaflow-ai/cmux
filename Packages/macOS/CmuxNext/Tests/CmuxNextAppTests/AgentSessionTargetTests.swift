import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextServer
import Testing

/// `cmux agent open <session> --host <peer>` (`agent.openSessionWorkspace`) and `cmux agent open-tab`: a peer's
/// name in `host`, or a `host/id` id, opens that machine's chat as a remote chat, decided by Rust
/// (`session_target`) before any workspace is made. Leo, 2026-12-08: "have me be able to see whichever sessions
/// are runnign what, evne if they're remote. our app should bea ble to handle the views".
@MainActor
struct AgentSessionTargetTests {
    static let lanes = [
        AgentActivityLane(id: "01a16a4d", name: "peer-b/cx3-s10-dots", title: "Dots", peer: "peer-b", parent: nil, state: .idle, since: nil, error: nil),
        AgentActivityLane(id: "01a256a9", name: "peer-c/feed-codex", title: "Feed", peer: "peer-c", parent: nil, state: .idle, since: nil, error: nil),
        AgentActivityLane(id: "local-1", name: "claude/cloud-demo", title: "Local", peer: nil, parent: nil, state: .idle, since: nil, error: nil,
                          agentSession: "harness-1", shortName: "cloud-demo"),
    ]

    static func store(live: Bool = true) -> AgentLaneStore {
        let store = AgentLaneStore()
        store.lanes = Dictionary(uniqueKeysWithValues: lanes.map { ($0.id, $0) })
        store.live = live
        return store
    }

    static func refusal(_ session: String, host: String?, store: AgentLaneStore = store()) -> String? {
        do {
            _ = try store.tabSession(session, host: host, localHost: "this-mac")
            return nil
        } catch let refusal as AgentSessionOpenRefusal {
            return refusal.description
        } catch {
            return "\(error)"
        }
    }

    @Test func theRustLibraryAnswers() {
        let facts = SessionTargetFacts(session: "x", host: nil, localHost: "this-mac", chiefHost: nil, lanesLive: true, lanes: [], peers: [])
        #expect(AgentLaneStore.sessionTarget(facts)?.kind == "open")
    }

    @Test func aPeerNameInHostOpensThatPeersChatAsARemoteChat() throws {
        for session in ["01a16a4d", "peer-b/01a16a4d", "cx3-s10-dots"] {
            let target = try Self.store().tabSession(session, host: "peer-b", localHost: "this-mac")
            #expect(target.session == "01a16a4d" && target.host == nil, "\(session)")
        }
    }

    @Test func aHostQualifiedIdOpensThatHostsChat() throws {
        let target = try Self.store().tabSession("peer-b/01a16a4d", host: nil, localHost: "this-mac")
        #expect(target.session == "01a16a4d" && target.host == nil)
    }

    @Test func anIdAskedOnTheMachineItMovedFromOpensItsLiveCopy() throws {
        let target = try Self.store().tabSession("01a256a9", host: "peer-b", localHost: "this-mac")
        #expect(target.session == "01a256a9" && target.host == nil)
    }

    @Test func aHostThatIsNoPeerIsRefusedNamingThePeers() {
        let refusal = Self.refusal("anything", host: "not-a-peer")
        #expect(refusal?.contains("not-a-peer") == true && refusal?.contains("peer-b, peer-c") == true, "\(refusal ?? "nil")")
    }

    @Test func anIdLiveOnTwoMachinesIsRefusedWithTheMachines() throws {
        let lanes = Self.lanes.map { SessionTargetFacts.Lane(id: $0.id, name: $0.name, peer: $0.peer) }
            + [SessionTargetFacts.Lane(id: "01a16a4d", name: "peer-a/other", peer: "peer-a")]
        func facts(host: String?) -> SessionTargetFacts {
            SessionTargetFacts(session: "01a16a4d", host: host, localHost: "this-mac", chiefHost: nil, lanesLive: true, lanes: lanes, peers: [])
        }
        let refused = try #require(AgentLaneStore.sessionTarget(facts(host: nil)), "the Rust library did not answer")
        #expect(refused.refusal?.kind == "ambiguousHosts" && refused.refusal?.hosts == ["peer-a", "peer-b"])
        do {
            _ = try refused.binding()
            Issue.record("not refused")
        } catch let refusal as AgentSessionOpenRefusal {
            #expect(refusal.description.contains("peer-a, peer-b"), "\(refusal.description)")
        } catch {
            Issue.record("not a refusal: \(error)")
        }
        // Choosing a machine binds its copy by the qualified id, which this Mac's acpmux routes.
        let bound = try #require(AgentLaneStore.sessionTarget(facts(host: "peer-b"))).binding()
        #expect(bound.session == "peer-b/01a16a4d" && bound.host == nil)
    }

    @Test func thisMacsChatOpensByItsHarnessIdAndAChiefHostStays() throws {
        let local = try Self.store().tabSession("harness-1", host: nil, localHost: "this-mac")
        #expect(local.session == "local-1" && local.host == nil)
        let chief = try Self.store().tabSession("cloud-demo", host: "chief:0001", localHost: "this-mac")
        #expect(chief.session == "cloud-demo" && chief.host == "chief:0001")
        let chiefHost = try Self.store().tabSession("s", host: "the-chief", localHost: "this-mac", chiefHost: "the-chief")
        #expect(chiefHost.session == "s" && chiefHost.host == "the-chief")
    }

    @Test func beforeTheWatchIsLiveAPeerChatBindsByItsQualifiedId() throws {
        let target = try AgentLaneStore().tabSession("01a99999", host: "peer-d", localHost: "this-mac")
        #expect(target.session == "peer-d/01a99999" && target.host == nil)
    }

    /// The watch writes a chat live on two peers under one id, once per peer (the second write replaces the first lane):
    /// the open still sees both machines. Before, only the last peer's lane was left and the open went to it.
    @Test func anIdTheWatchWroteFromTwoPeersIsRefusedWithBoth() {
        let store = AgentLaneStore()
        store.live = true
        for peer in ["peerone", "peertwo"] {
            store.set("01a25d66", AgentActivityLane(id: "01a25d66", name: "\(peer)/dup", title: "Dup", peer: peer, parent: nil,
                                                    state: .idle, since: nil, error: nil))
        }
        #expect(Self.refusal("01a25d66", host: nil, store: store)?.contains("peerone") == true)
        #expect(Self.refusal("01a25d66", host: nil, store: store)?.contains("peertwo") == true)
        let chosen = try? store.tabSession("01a25d66", host: "peertwo", localHost: "this-mac")
        #expect(chosen?.session == "peertwo/01a25d66")
        store.set("01a25d66", nil)
        #expect(store.peerCopies["01a25d66"] == nil)
    }

    /// `cmux agent open --host <this Mac's name>` run on that Mac opens its chat here, recorded with this Mac's acpmux
    /// host, never refused as another machine's chat or "not a machine this Mac mirrors".
    @Test func aHostNamingThisMacOpensItsChatHere() throws {
        let store = Self.store()
        let names = ["this-mac-name"]
        #expect(try store.tabSession("local-1", host: "This-Mac-Name", localHost: "this-mac", localNames: names) == ("local-1", "this-mac"))
        #expect(try store.tabSession("cloud-demo", host: "this-mac-name", localHost: "this-mac", localNames: names) == ("local-1", "this-mac"))
        #expect(try store.tabSession("fresh-id", host: "this-mac-name", localHost: "this-mac", localNames: names) == ("fresh-id", "this-mac"))
    }

    /// A host that is no peer is refused naming every acpmux peer this Mac mirrors (Settings > Devices' `peer:` rows),
    /// a peer with no live chat included, not only the peers whose chats the lanes list.
    @Test func anUnknownHostIsRefusedNamingTheMirroredPeers() {
        let listing = DeviceListing(network: .init(kind: "tailscale", up: true), devices: [
            .init(id: "peer:peer-e", name: "peer-e", roles: ["runs-agents"], state: "offline"),
            .init(id: "peer:peer-b", name: "peer-b", roles: ["runs-agents"], state: "connected"),
            .init(id: "paired:phone-1", name: "Phone", kind: "phone", roles: ["uses-this"], state: "connected"),
        ])
        #expect(listing.acpmuxPeerNames == ["peer-b", "peer-e"])
        do {
            _ = try Self.store().tabSession("x", host: "not-a-peer", localHost: "this-mac", peers: listing.acpmuxPeerNames)
            Issue.record("not refused")
        } catch {
            #expect("\(error)" == "not-a-peer is not a machine this Mac mirrors. Choose one of: peer-b, peer-c, peer-e.")
        }
    }
}

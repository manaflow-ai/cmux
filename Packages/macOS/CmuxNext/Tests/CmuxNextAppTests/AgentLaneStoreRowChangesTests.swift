import CmuxNextAgentActivity
import Foundation
import Testing

/// A sidebar row reads its chats' lanes, the Chief that owns them and whether the watch is live. Each write of one
/// names the sessions concerned (`WorkspaceRowChanges`), and the same write again names nothing.
@MainActor @Suite struct AgentLaneStoreRowChangesTests {
    static func lane(_ id: String, step: String = "start", state: AgentActivityLane.State = .working, peer: String? = nil,
                     parent: String? = nil, cwd: String? = nil, pullRequests: [String] = [], chief: (key: String, id: String)? = nil) -> AgentActivityLane {
        AgentActivityLane(id: id, name: id, title: "Agent", peer: peer, parent: parent, state: state,
                          since: Date(timeIntervalSince1970: 1_000), error: nil, harness: "claude", step: step,
                          cwd: cwd, pullRequests: pullRequests, chiefChildren: chief?.key, chiefParticipant: chief?.id)
    }

    @Test func aLaneWriteNamesItsSessionAndTheSameLaneAgainNothing() {
        let probe = RowChangesProbe(), store = AgentLaneStore(rows: probe.rows)
        #expect(probe.took { store.set("s-1", Self.lane("s-1")) } == ["session:s-1"])
        #expect(probe.took { store.set("s-1", Self.lane("s-1")) }.isEmpty)
        #expect(probe.took { store.set("s-1", Self.lane("s-1", step: "next")) } == ["session:s-1"])
        #expect(probe.took { store.set("s-1", nil) } == ["session:s-1"])
        #expect(probe.took { store.set("s-1", nil) }.isEmpty)
    }

    /// One session's write is one report of one workspace, whatever the store holds: 5 lanes or 5,000.
    @Test(arguments: [5, 5_000]) func oneSessionsWriteIsOneReportAmongManyLanes(count: Int) {
        let probe = RowChangesProbe(), store = AgentLaneStore(rows: probe.rows)
        store.lanes = Dictionary(uniqueKeysWithValues: (0..<count).map { ("s-\($0)", Self.lane("s-\($0)")) })
        let published = probe.rows.published, named = probe.rows.named
        for step in 0..<10 { store.set("s-3", Self.lane("s-3", step: "step \(step)")) }
        #expect(probe.rows.published - published == 10)
        #expect(probe.rows.named - named == 10)
    }

    @Test func aPageNamesTheSessionsThatDifferInOneReportAndTheSamePageNothing() {
        let probe = RowChangesProbe(), store = AgentLaneStore(rows: probe.rows)
        let page = ["a": Self.lane("a"), "b": Self.lane("b"), "c": Self.lane("c")]
        #expect(probe.took { store.lanes = page } == ["session:a", "session:b", "session:c"])
        #expect(probe.reports.count == 1)
        #expect(probe.took { store.lanes = page }.isEmpty)
        // b's step moved, c ended, d came; a is as it was.
        let next = ["a": Self.lane("a"), "b": Self.lane("b", step: "next"), "d": Self.lane("d")]
        #expect(probe.took { store.lanes = next } == ["session:b", "session:c", "session:d"])
        #expect(probe.reports.count == 1)
        #expect(store.lanes == next)
        #expect(probe.took { store.lanes = [:] } == ["session:a", "session:b", "session:d"])
        #expect(store.lanes.isEmpty)
    }

    /// A row reads the Chief of its chat by the chat's `parent`: a Chief's entry that comes, changes or goes names
    /// the chats under that key, and no other chat.
    @Test func aChiefsEntryNamesTheChatsUnderItsKey() {
        let probe = RowChangesProbe(), store = AgentLaneStore(rows: probe.rows)
        store.lanes = ["kid-1": Self.lane("kid-1", parent: "key-1"), "kid-2": Self.lane("kid-2", parent: "key-1"),
                       "other": Self.lane("other", parent: "key-2"), "loose": Self.lane("loose"),
                       "mirrored": Self.lane("mirrored", peer: "peer-1", parent: "key-1")]
        let came = probe.took { store.set("home", Self.lane("home", chief: ("key-1", "chief-a"))) }
        #expect(came == ["session:home", "session:kid-1", "session:kid-2"])
        #expect(store.chiefParticipants == ["key-1": "chief-a"])
        // The Chief's own step changes no entry: only its own row.
        #expect(probe.took { store.set("home", Self.lane("home", step: "next", chief: ("key-1", "chief-a"))) } == ["session:home"])
        #expect(probe.took { store.set("home", Self.lane("home", step: "next", chief: ("key-1", "chief-b"))) }
            == ["session:home", "session:kid-1", "session:kid-2"])
        // A chat that moves under another key is read by its new key from then on.
        #expect(probe.took { store.set("kid-2", Self.lane("kid-2", parent: "key-2")) } == ["session:kid-2"])
        #expect(probe.took { store.set("home", nil) } == ["session:home", "session:kid-1"])
        #expect(store.chiefParticipants.isEmpty)
    }

    /// The first page of a run says all (the rows that leave are of sessions the store has no lane for); a gap names
    /// nothing when it starts, and when it ends only the sessions the page and the gap do not share.
    @Test func theWatchGoingLiveNamesTheSessionsTheGapChanged() {
        let probe = RowChangesProbe(), store = AgentLaneStore(rows: probe.rows)
        store.lanes = ["a": Self.lane("a"), "b": Self.lane("b")]
        #expect(probe.took { store.live = true }.isEmpty)
        #expect(probe.alls == ["AgentLaneStore.live"])
        #expect(probe.took { store.live = true }.isEmpty && probe.alls.isEmpty)
        #expect(probe.took { store.live = false }.isEmpty && probe.alls.isEmpty)
        #expect(store.beforeGap == ["a", "b"])
        #expect(probe.took { store.live = false }.isEmpty && probe.alls.isEmpty)
        store.lanes = [:]
        store.lanes = ["b": Self.lane("b"), "c": Self.lane("c")]
        #expect(probe.took { store.live = true } == ["session:a", "session:c"])
        #expect(probe.alls.isEmpty && store.beforeGap == nil)
    }

    /// A pull request answer is read through the lanes that ask for it: its folder's, or a pull request it opened.
    @Test func anAnswersKeyNamesTheSessionsAskingForIt() {
        let probe = RowChangesProbe(), store = AgentLaneStore(rows: probe.rows)
        let url = "https://github.com/o/r/pull/1"
        store.lanes = ["folder": Self.lane("folder", cwd: "/src/app"), "opened": Self.lane("opened", cwd: "/src/other", pullRequests: [url]),
                       "mirrored": Self.lane("mirrored", peer: "peer-1", cwd: "/src/app"), "none": Self.lane("none")]
        #expect(probe.took { store.rowsChanged(asking: ["/src/app"]) } == ["session:folder"])
        #expect(probe.took { store.rowsChanged(asking: [url, "/src/app"]) } == ["session:folder", "session:opened"])
        #expect(probe.reports.count == 1)
        #expect(probe.took { store.rowsChanged(asking: ["/src/nobody"]) }.isEmpty)
        store.set("folder", Self.lane("folder", cwd: "/src/moved"))
        #expect(probe.took { store.rowsChanged(asking: ["/src/app"]) }.isEmpty)
        #expect(store.sessions(asking: ["/src/moved", "/src/other"]) == ["folder", "opened"])
        store.set("opened", nil)
        #expect(store.sessions(asking: [url, "/src/other"]).isEmpty)
    }
}

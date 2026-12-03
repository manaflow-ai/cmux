import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// CHATS-LIVE / X5-1: a list that shows the hub's chats patches the rows told changed, so the hub
/// says which chat each `listRevision` was about. A notice names its one chat; a page names none.
@MainActor
@Suite struct AcpmuxSessionChangesTests {
    @Test func theChatsToldSinceARevision() {
        var changes = AcpmuxSessionChanges()
        changes.note(1, nil)
        changes.note(2, "a")
        changes.note(3, "b")
        changes.note(4, "a")
        #expect(changes.since(1) == ["a", "b"])
        #expect(changes.since(3) == ["a"])
        #expect(changes.since(4) == [])
        // A page landed after 0: every chat may have changed.
        #expect(changes.since(0) == nil)
    }

    @Test func aReaderBehindWhatIsKeptReadsEveryRow() {
        var changes = AcpmuxSessionChanges()
        for n in 1...(AcpmuxSessionChanges.capacity + 10) { changes.note(n, "c\(n % 7)") }
        #expect(changes.since(5) == nil)
        #expect(changes.since(AcpmuxSessionChanges.capacity + 9) == ["c\((AcpmuxSessionChanges.capacity + 10) % 7)"])
    }

    static func session(_ id: String, status: String) throws -> AcpmuxSession {
        try #require(AcpmuxSession(AcpmuxDeltaTests.json(#"{"sessionId":"\#(id)","harness":"claude","cwd":"/p","status":"\#(status)"}"#)))
    }

    /// The hub's writes: one chat's row (a notice, a follow) names that chat; a page (the first
    /// or a later one) or a whole list put in at once names none, nor does a row the cap lets go.
    @Test func theHubNamesTheChatEachWriteWasAbout() throws {
        let hub = AcpmuxHub()
        hub.sessions = ["a": try Self.session("a", status: "idle")]
        let start = hub.listRevision
        hub.setSession("b", try Self.session("b", status: "running"))
        hub.setSession("a", try Self.session("a", status: "waiting"))
        #expect(hub.changedSessions(since: start) == ["a", "b"])
        hub.setSession("b", nil)
        #expect(hub.changedSessions(since: start + 2) == ["b"])
        hub.sessions = [:]
        #expect(hub.changedSessions(since: start) == nil, "a whole list named a chat")
        #expect(hub.changedSessions(since: hub.listRevision) == [])
    }

    /// Through the wire: the watch's first page names no chat; a `session_changed` row carries its
    /// archived tag and is this Mac's own, as the Chats list's page reads them.
    @Test func aToldChatReadsAsTheListsPageReadsIt() async throws {
        let notice = AcpmuxDeltaTests.json(#"""
        {"sessionId":"s2","kind":"updated","recordKind":"agent_message_chunk","seq":5,
         "session":{"sessionId":"s2","name":"New","harness":"claude","cwd":"/tmp/n","status":"running","lastSeq":5,"tags":{"archived":true}}}
        """#)
        let hub = AcpmuxHub()
        await hub.bind(try await AcpmuxDeltaTests.Mac(afterWatch: [("_acpmux/session_changed", notice)])
            .link().openChannel(service: "acpmux", args: [:]))
        await AcpmuxDeltaTests.waitUntil { hub.sessions["s2"] != nil }
        #expect(hub.changedSessions(since: 0) == nil, "the first page named a chat")
        let live = LiveWorkspaceCreationBackend.live(try #require(hub.sessions["s2"]))
        #expect(live.status == "running" && live.archived && live.local)
        let peer = try #require(AcpmuxSession(AcpmuxDeltaTests.json(#"{"sessionId":"p","harness":"claude","cwd":"/p","status":"idle","peer":"mini"}"#)))
        #expect(!LiveWorkspaceCreationBackend.live(peer).local)
    }
}

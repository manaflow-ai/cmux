import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// cmux Wrapped's read of a Mac's `_acpmux/sessions` rows: what a row counts as, and which rows count at all.
@Suite struct LiveWrappedTests {
    static func row(_ json: String) -> JSONValue {
        try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    @Test func aRowReadsItsTimesTurnsModelAndPullRequests() {
        let page = LiveWorkspaceCreationBackend.wrappedPage(Self.row(#"""
        {"sessions":[{"sessionId":"s1","name":"claude-1","title":"Fix CI","harness":"claude","cwd":"/Users/me/src/app",
          "status":"idle","createdAt":1767225600000,"updatedAt":1767229200000,"turnCount":12,"model":"claude-opus-4-5",
          "pullRequests":["https://github.com/o/r/pull/7"],"createdBy":{"kind":"person"}}],
         "nextCursor":"s1"}
        """#), macID: "m1")
        #expect(page.next == "s1")
        let session = try! #require(page.sessions.first)
        #expect(session.id == "s1")
        #expect(session.macID == "m1")
        #expect(session.title == "Fix CI")
        #expect(session.createdAt == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(session.updatedAt == Date(timeIntervalSince1970: 1_767_229_200))
        #expect(session.turns == 12)
        #expect(session.model == "claude-opus-4-5")
        #expect(session.pullRequests == ["https://github.com/o/r/pull/7"])
        #expect(!session.startedByAgent)
    }

    @Test func sessionsAnAgentStartedCountAsTheAgents() {
        for field in [#""spawnedBy":"p""#, #""startedBy":"p""#, #""parent":"p""#, #""createdBy":{"kind":"agent"}"#] {
            let session = LiveWorkspaceCreationBackend.wrappedSession(Self.row(
                #"{"sessionId":"s","harness":"codex","createdAt":1767225600000,"#+field+"}"), macID: "m")
            #expect(session?.startedByAgent == true, "\(field)")
        }
    }

    @Test func peersOneShotsAndRowsWithoutAStartAreLeftOut() {
        for json in [#"{"sessionId":"s","harness":"claude","createdAt":1767225600000,"peer":"other-mac"}"#,
                     #"{"sessionId":"s","harness":"claude","createdAt":1767225600000,"ephemeral":true}"#,
                     #"{"sessionId":"s","harness":"claude"}"#,
                     #"{"sessionId":"s","createdAt":1767225600000}"#] {
            #expect(LiveWorkspaceCreationBackend.wrappedSession(Self.row(json), macID: "m") == nil, "\(json)")
        }
    }
}

import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A chat on another machine whose tab names it by another id than acpmux's (a session name, or the
/// id from before the tab was rebound there): the page opens the session that machine's daemon
/// attached (`tabSessionId`), so its prompt, cancel and permission answers must be the pane's too,
/// not refused as `transport.session_not_in_pane`.
@Suite
struct AgentPaneTabSessionScopeTests {
    private static func prompt(_ session: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 9, "method": "session/prompt", "params": ["sessionId": session, "prompt": []]]
    }

    @Test func theSessionARemoteWatchAttachedIsThePanes() {
        let sessions = AcpmuxPaneSessions()
        sessions.add("lane/review")
        #expect(Self.refusal(Self.prompt("acp-review-1"), sessions) != nil)
        sessions.observeTabSession(["id": 3, "result": ["sessions": [], "tabSessionId": "acp-review-1"]], replyTo: "_acpmux/watch")
        #expect(sessions.contains("acp-review-1"))
        #expect(Self.refusal(Self.prompt("acp-review-1"), sessions) == nil)
    }

    @Test func raceParentUsesThePaneSessionScope() throws {
        let sessions = AcpmuxPaneSessions()
        sessions.add("race-parent")
        let frame: [String: Any] = [
            "jsonrpc": "2.0", "id": 10, "method": "_acpmux/race/list",
            "params": ["parent": "race-parent"],
        ]
        if case .failure = AcpmuxPaneMethods.decideFrame(try Self.json(frame), isFirst: false) {
            Issue.record("race request was refused by the native relay")
        }
        #expect(Self.refusal(frame, sessions) == nil)
        var outside = frame
        outside["params"] = ["parent": "other"]
        #expect(Self.refusal(outside, sessions) != nil)
    }

    /// The session refusal of the frame's whole check (cmux-agent-pane-policy `check_frame`), nil when
    /// the check refuses it for no session.
    private static func refusal(_ frame: [String: Any], _ sessions: AcpmuxPaneSessions) -> AgentPaneTransportError? {
        let snapshot = AgentPaneTransport.Snapshot(isFirst: false, sessions: sessions, options: AcpmuxPermissionOptions())
        guard let text = try? json(frame),
              case .refuse(.refuse(let error, _, _, _), _) = AgentPaneTransport.checkOne(text, snapshot),
              error == .sessionNotInPane else { return nil }
        return error
    }

    private static func json(_ frame: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
    }

    @Test func onlyAWatchReplyNamesIt() {
        let sessions = AcpmuxPaneSessions()
        sessions.observeTabSession(["id": 3, "result": ["tabSessionId": "from-attach"]], replyTo: "_acpmux/attach")
        sessions.observeTabSession(["id": 3, "result": ["tabSessionId": ""]], replyTo: "_acpmux/watch")
        sessions.observeTabSession(["method": "_acpmux/watch", "result": ["tabSessionId": "notice"]], replyTo: "_acpmux/watch")
        sessions.observeTabSession(["id": 3, "result": ["tabSessionId": 7]], replyTo: "_acpmux/watch")
        #expect(!sessions.contains("from-attach") && !sessions.contains("") && !sessions.contains("notice"))
        #expect(sessions.isUnstarted)
    }
}

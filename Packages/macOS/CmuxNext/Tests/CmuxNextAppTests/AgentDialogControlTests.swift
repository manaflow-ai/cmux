import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

    private func call(_ router: ControlRouter, _ method: String, _ params: [String: JSONValue]) async -> Result<JSONValue, ControlError> {
        await router.handle(ControlRequest(id: "1", method: method, params: params))
    }

    @Test func listShowsThePendingPromptsOfEverySession() async throws {
        let line = FakeLine()
        let reply = try await call(router(desk(line)), "feed.list", ["pending_only": true]).get()
        let items = try #require(reply["items"]?.arrayValue)
        #expect(items.count == 2)
        let tool = try #require(items.first { $0["request_id"]?.stringValue == "perm-tool" })
        #expect(tool["id"]?.stringValue == "perm-tool")
        #expect(tool["kind"]?.stringValue == "permissionRequest")
        #expect(tool["status"]?.stringValue == "pending")
        #expect(tool["session_id"]?.stringValue == "s-tool")
        #expect(tool["title"]?.stringValue == "Run rm -rf build")
        #expect(tool["command"]?.stringValue == "rm -rf build")
        let ask = try #require(items.first { $0["request_id"]?.stringValue == "perm-ask" })
        #expect(ask["kind"]?.stringValue == "question")
        #expect(ask["tab_id"]?.stringValue == "tab_ask")
        let question = try #require(ask["questions"]?.arrayValue?.first)
        #expect(question["prompt"]?.stringValue == "Which database?")
        #expect(question["options"]?.arrayValue?.compactMap { $0["label"]?.stringValue } == ["Postgres", "SQLite"])
        let list = try #require(line.sent.first { $0.method == "_acpmux/sessions" })
        #expect(list.params["status"] == nil)
        #expect(list.params["limit"] as? Int == 64)
        // Each session's info once; their order is AcpmuxPendingReadsTests' (local first, at once).
        #expect(line.sent.filter { $0.method == "_acpmux/info" }.compactMap { $0.params["sessionId"] as? String }.sorted()
            == ["gcp/offline", "s-ask", "s-tool"])
    }

    @Test func listWithNoAcpmuxIsEmpty() async throws {
        let reply = try await call(router(desk(nil)), "feed.list", [:]).get()
        #expect(reply["items"]?.arrayValue?.isEmpty == true)
    }

    @Test func aPermissionIsDeniedWithItsRejectOption() async throws {
        let line = FakeLine()
        _ = try await call(router(desk(line)), "feed.permission.reply", ["request_id": "perm-tool", "mode": "deny"]).get()
        let respond = try #require(line.responds.first)
        #expect(respond["sessionId"] as? String == "s-tool")
        #expect(respond["permissionId"] as? String == "perm-tool")
        #expect(respond["optionId"] as? String == "no")
    }

    @Test(arguments: ["allow", "always", "bypassPermissions", "acceptEdits"])
    func aPermissionIsNeverAllowedFromTheSocket(mode: String) async throws {
        let line = FakeLine()
        let result = await call(router(desk(line)), "feed.permission.reply", ["request_id": "perm-tool", "mode": .string(mode)])
        guard case .failure(let error) = result else { Issue.record("\(mode) was accepted"); return }
        #expect(error.code == "person_required")
        #expect(line.responds.isEmpty)
    }

    @Test func aQuestionIsAnsweredInTheHarnessShape() async throws {
        let line = FakeLine()
        _ = try await call(router(desk(line)), "feed.question.reply", ["request_id": "perm-ask", "selections": ["sqlite"]]).get()
        let respond = try #require(line.responds.first)
        #expect(respond["sessionId"] as? String == "s-ask")
        #expect(respond["optionId"] as? String == "ok")
        #expect((respond["answers"] as? [String: Any])?["Which database?"] as? String == "SQLite")
    }

    @Test func aQuestionAnswerByItemKeyAndOtherText() async throws {
        let line = FakeLine()
        _ = try await call(router(desk(line)), "feed.question.reply", ["request_id": "perm-ask", "selections": ["DB=MySQL"]]).get()
        #expect((line.responds.first?["answers"] as? [String: Any])?["Which database?"] as? String == "MySQL")
    }

    @Test func aToolPermissionTakesNoQuestionAnswer() async {
        let line = FakeLine()
        let result = await call(router(desk(line)), "feed.question.reply", ["request_id": "perm-tool", "selections": ["Allow"]])
        guard case .failure(let error) = result else { Issue.record("a tool permission took an answer"); return }
        #expect(error.code == "invalid_params")
        #expect(line.responds.isEmpty)
    }

    @Test func anUnknownRequestIsNotFound() async {
        let result = await call(router(desk(FakeLine())), "feed.permission.reply", ["request_id": "gone", "mode": "deny"])
        guard case .failure(let error) = result else { Issue.record("an unknown request was answered"); return }
        #expect(error.code == "not_found")
    }

    @Test func anAnsweredDialogIsListedWithAll() async throws {
        let line = FakeLine()
        let router = router(desk(line))
        _ = try await call(router, "feed.permission.reply", ["request_id": "perm-tool", "mode": "deny"]).get()
        line.pending["s-tool"] = []
        let pending = try await call(router, "feed.list", ["pending_only": true]).get()
        #expect(pending["items"]?.arrayValue?.compactMap { $0["request_id"]?.stringValue } == ["perm-ask"])
        let all = try await call(router, "feed.list", ["pending_only": false]).get()
        let denied = try #require(all["items"]?.arrayValue?.first { $0["request_id"]?.stringValue == "perm-tool" })
        #expect(denied["status"]?.stringValue == "denied")
    }
}

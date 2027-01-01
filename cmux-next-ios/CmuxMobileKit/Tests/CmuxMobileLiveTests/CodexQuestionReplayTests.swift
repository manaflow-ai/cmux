import CmuxAgentQuestion
@testable import CmuxMobileAgentChat
@testable import CmuxMobileLive
import CmuxMobileFeed
import CmuxMobileTransport
import Foundation
import Testing

@MainActor
@Suite struct CodexQuestionReplayTests {
    private final class Source: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "Test", harness: "codex", agentName: "Codex",
                                          cwd: "/", workspaceTitle: "Test", macName: "Mac")
        var sent: [AgentClientIntent] = []
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
        func send(_ intent: AgentClientIntent) { sent.append(intent) }
    }

    private func apply(_ kind: String, _ body: String, to store: AgentChatStore) throws {
        let data = Data(#"{"dir":"mux","kind":"\#(kind)","msg":\#(body)}"#.utf8)
        let frame = try JSONDecoder().decode(JSONValue.self, from: data)
        for event in AcpmuxRecords(sessionID: "s").map(frame) { store.apply(event) }
    }

    private func start(_ store: AgentChatStore, delivery: String = "async") throws {
        try apply("user_message", #"{"turnId":"t","text":"Plan"}"#, to: store)
        try apply("permission_request", ask(delivery), to: store)
    }

    private func ask(_ delivery: String) -> String {
        #"""
        {"permissionId":"p","request":{
          "toolCall":{"toolCallId":"call","_meta":{"codexAppServer":{"question":true,"delivery":"\#(delivery)"}},
            "rawInput":{"questions":[{"id":"q0","question":"Season?","options":[{"label":"Spring"},{"label":"Summer"}]}]}},
          "options":[{"optionId":"answer","kind":"allow_once"},{"optionId":"skip","kind":"reject_once"}]}}
        """#
    }

    @Test func completionKeepsAsyncQuestionUntilItsOwnDecision() throws {
        let source = Source()
        let store = AgentChatStore(source: source)
        try start(store)
        try apply("permission_request", ask("async"), to: store)
        try apply("turn_result", #"{"turnId":"t","status":"completed"}"#, to: store)
        #expect(store.turns.last?.items.count == 1)
        #expect(source.sent.isEmpty)
        let question = try #require(store.pendingQuestion)
        var card = AgentQuestionCardState(question: question)
        guard case .submit(let answer) = card.send(.click(row: 1)) else {
            Issue.record("The second choice should submit")
            return
        }
        store.answer(question, with: answer)
        #expect(source.sent == [.answerQuestion(questionId: "p", answer: answer)])
        let reply = try question.reply(answer)
        #expect(reply.optionId == "answer")
        #expect(reply.answers == ["q0": ["answers": ["Summer"]]])
        store.apply(.clientError("Send failed"))
        #expect(store.pendingQuestion == question)
        #expect(source.sent.count == 1)

        try apply("permission_decision", #"""
        {"permissionId":"p","outcome":{"outcome":"selected","optionId":"answer",
          "_meta":{"updatedInput":{"answers":{"q0":{"answers":["Summer"]}}}}}}
        """#, to: store)
        try apply("permission_request", ask("async"), to: store)
        #expect(store.pendingQuestion == nil)
        #expect(store.turns.last?.question("p")?.state == .answered(answer))
        #expect(store.turns.last?.question("p")?.transcriptText == "Season?\n✓ Summer")
        #expect(store.turns.last?.items.count == 1)
    }

    @Test func onlyAnExplicitSkipSurvivesReplayAsSkipped() throws {
        for (outcome, skipped) in [
            (#"{"outcome":"selected","optionId":"skip"}"#, true),
            (#"{"outcome":"cancelled"}"#, false),
            (#"{"outcome":"cancelled","optionId":"skip"}"#, false),
            (#"{"outcome":"selected","optionId":"unknown"}"#, false),
        ] {
            let source = Source()
            let store = AgentChatStore(source: source)
            try start(store)
            try apply("turn_result", #"{"turnId":"t","status":"completed"}"#, to: store)
            #expect(store.pendingQuestion != nil)
            try apply("permission_decision", #"{"permissionId":"p","outcome":\#(outcome)}"#, to: store)
            // Reconnect can replay the request and a late decision for the same id.
            try apply("permission_request", ask("async"), to: store)
            let late = skipped ? #"{"outcome":"cancelled"}"# : #"{"outcome":"selected","optionId":"skip"}"#
            try apply("permission_decision", #"{"permissionId":"p","outcome":\#(late)}"#, to: store)
            #expect(store.turns.last?.items.count == 1)
            #expect(store.pendingQuestion == nil)
            let question = try #require(store.turns.last?.question("p"))
            let data = try JSONEncoder().encode(question)
            let saved = try AgentQuestionJSON(data: data)
            #expect(saved.at("state/kind") == "cancelled")
            #expect(saved.at("state/reason") == (skipped ? .string("skipped") : nil))
            let restored = try JSONDecoder().decode(AgentQuestion.self, from: data)
            #expect(restored == question)
            #expect(restored.state == (skipped ? .skipped : .cancelled))
            #if os(iOS)
            let label = try #require(restored.state.cancellationLabel)
            #expect(label.symbol == (skipped ? "forward.end.circle" : "xmark.circle"))
            #expect(!label.title.isEmpty)
            #endif
            var card = AgentQuestionCardState(question: restored)
            #expect(card.send(.click(row: 1)) == .none)
            #expect(card.send(.submit) == .none)
            #expect(source.sent.isEmpty)
        }
    }

    @Test func skipMustBeTheOfferedBackgroundRejectOption() throws {
        for request in [ask("sync"), ask("async").replacingOccurrences(of: #""skip""#, with: #""decline""#)] {
            let source = Source()
            let store = AgentChatStore(source: source)
            try apply("user_message", #"{"turnId":"t","text":"Plan"}"#, to: store)
            try apply("permission_request", request, to: store)
            try apply("permission_decision", #"{"permissionId":"p","outcome":{"outcome":"selected","optionId":"skip"}}"#, to: store)
            #expect(store.turns.last?.question("p")?.state == .cancelled)
            #expect(source.sent.isEmpty)
        }
    }

    @Test func blockingQuestionsAndInterruptedTurnsStillClose() throws {
        for (delivery, status) in [("sync", "completed"), ("async", "cancelled"), ("async", "failed"), ("async", "error")] {
            let source = Source()
            let store = AgentChatStore(source: source)
            try start(store, delivery: delivery)
            try apply("turn_result", #"{"turnId":"t","status":"\#(status)"}"#, to: store)
            #expect(store.turns.last?.question("p")?.state == .cancelled)
            #expect(source.sent.isEmpty)
        }
    }

    @Test func feedAndChatAgreeOnRecordedDecisions() async throws {
        for (outcome, expected) in [
            (#"{"outcome":"selected","optionId":"skip"}"#, AgentQuestion.State.skipped),
            (#"{"outcome":"cancelled","optionId":"skip"}"#, .cancelled),
            (#"{"outcome":"selected","optionId":"unknown"}"#, .cancelled),
        ] {
            let source = Source()
            let chat = AgentChatStore(source: source)
            try start(chat)
            try apply("turn_result", #"{"turnId":"t","status":"completed"}"#, to: chat)
            let decision = #"{"permissionId":"p","outcome":\#(outcome)}"#
            try apply("permission_decision", decision, to: chat)
            let request = ask("async")
            let late = expected == .skipped ? #"{"outcome":"cancelled"}"# : #"{"outcome":"selected","optionId":"skip"}"#
            let page = #"""
            {"events":[
              {"sessionId":"s","seq":1,"dir":"mux","kind":"permission_request","msg":\#(request)},
              {"sessionId":"s","seq":2,"dir":"mux","kind":"permission_decision","msg":\#(decision)},
              {"sessionId":"s","seq":3,"dir":"mux","kind":"permission_decision","msg":{"permissionId":"p","outcome":\#(late)}}]}
            """#
            let log = CommandLog()
            let mac = MockMacLink { _, data in
                guard let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let method = rpc["method"] as? String, let id = rpc["id"] else { return [] }
                func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
                switch method {
                case "initialize": return [reply(#"{"protocolVersion":1}"#)]
                case "_acpmux/events": log.append(method, nil); return [reply(page)]
                case "_acpmux/permission_respond": log.append(method, nil); return [reply("{}")]
                default: return [reply(#"{"sessions":[]}"#)]
                }
            }
            let hub = AcpmuxHub()
            await hub.bind(try await mac.openChannel(service: "acpmux", args: [:]))
            let store = FeedStore(items: [])
            let feed = LiveFeed(store: store, hub: hub, place: { _ in nil })
            store.actions = feed
            let body = try JSONDecoder().decode(JSONValue.self, from: Data(request.utf8))
            let pending = AcpmuxHub.WatchEvent.permissionPending(sessionID: "s", permissionID: "p", request: try #require(body["request"]))
            feed.handle(pending, sessions: [:])
            let row = try #require(AcpmuxSession(.object(["sessionId": .string("s"), "lastSeq": .number(3)])))
            let event = AcpmuxHub.WatchEvent.sessionChanged(row, recordKind: "permission_decision", seq: 3)
            feed.handle(event, sessions: [:])
            feed.handle(event, sessions: [:])
            #expect(store.item(id: "ask-p")?.needsYou == false)
            try await waitUntil("the recorded decision") {
                guard case .question(let question) = store.item(id: "ask-p")?.kind else { return false }
                return question.state == expected
            }
            feed.handle(pending, sessions: [:])
            #expect(store.items.count == 1)
            #expect(feed.waitingFor.isEmpty)
            #expect(chat.turns.last?.question("p")?.state == expected)
            #expect(source.sent.isEmpty)
            #expect(log.count == 1 && log.contains("_acpmux/events"))
        }
    }

    @Test func feedDeclineNeedsASuccessfulSendAndAnOfferedBackgroundSkip() async throws {
        for (delivery, fails) in [("async", false), ("async", true), ("sync", false)] {
            let log = CommandLog()
            let mac = MockMacLink { _, data in
                guard let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let method = rpc["method"] as? String, let id = rpc["id"] else { return [] }
                func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
                switch method {
                case "initialize": return [reply(#"{"protocolVersion":1}"#)]
                case "_acpmux/permission_respond":
                    let params = rpc["params"] as? [String: Any]
                    log.append(params?["optionId"] as? String ?? "-", nil)
                    if fails { return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"Send failed"}}"#.utf8)] }
                    return [reply("{}")]
                default: return [reply(#"{"sessions":[]}"#)]
                }
            }
            let hub = AcpmuxHub()
            await hub.bind(try await mac.openChannel(service: "acpmux", args: [:]))
            let store = FeedStore(items: [])
            let feed = LiveFeed(store: store, hub: hub, place: { _ in nil })
            store.actions = feed
            let body = try JSONDecoder().decode(JSONValue.self, from: Data(ask(delivery).utf8))
            feed.handle(.permissionPending(sessionID: "s", permissionID: "p", request: try #require(body["request"])), sessions: [:])
            #expect(log.count == 0)
            store.decline("ask-p")
            store.decline("ask-p")
            try await waitUntil("the Feed decline to settle") {
                guard let item = store.item(id: "ask-p"), log.contains("skip") else { return false }
                return fails ? item.error != nil : item.resolution == (delivery == "async" ? "Skipped" : "Declined")
            }
            guard case .question(let question) = store.item(id: "ask-p")?.kind else { Issue.record("Missing question"); return }
            #expect(question.state == (fails ? .pending : delivery == "async" ? .skipped : .cancelled))
            #expect(log.count == 1)
        }
    }

    @Test func feedIgnoresUnrelatedTruncatedAndStaleReceipts() throws {
        let store = FeedStore(items: [])
        let feed = LiveFeed(store: store, hub: nil, place: { _ in nil })
        func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
        let request = ask("async")
        let body = try json(request)
        feed.handle(.permissionPending(sessionID: "s", permissionID: "p", request: try #require(body["request"])), sessions: [:])
        let row = try #require(AcpmuxSession(.object(["sessionId": .string("s"), "lastSeq": .number(2)])))
        feed.handle(.sessionsRead([row]), sessions: [:])
        let closed = try #require(store.item(id: "ask-p"))
        #expect(closed.resolution == "Resolved")
        #expect(!closed.needsYou)
        let original = #"{"sessionId":"s","seq":1,"dir":"mux","kind":"permission_request","msg":\#(request)}"#
        let skip = #"{"sessionId":"s","seq":2,"dir":"mux","kind":"permission_decision","msg":{"permissionId":"p","outcome":{"outcome":"selected","optionId":"skip"}}}"#
        for page in [
            [skip], [skip, original, skip],
            [original.replacingOccurrences(of: "Season?", with: "Different?"), skip],
            [original, skip.replacingOccurrences(of: "permission_decision", with: "permission_resolved")],
            [original, skip.replacingOccurrences(of: "mux", with: "in")],
            [original, skip.replacingOccurrences(of: #""s""#, with: #""other""#)],
            [original, skip.replacingOccurrences(of: "selected", with: "expired")],
            [original, skip.replacingOccurrences(of: #""skip""#, with: "false")],
            [original, skip.replacingOccurrences(of: "2", with: "3")],
        ] {
            feed.recordClosures(try page.map(json), for: ["p": closed], sessionID: "s", through: 2)
            #expect(store.item(id: "ask-p") == closed)
        }
        var newer = closed
        newer.attempt += 1
        store.upsert(newer, atTop: false)
        feed.recordClosures(try [original, skip].map(json), for: ["p": closed], sessionID: "s", through: 2)
        #expect(store.item(id: "ask-p") == newer)
    }

    @MainActor private final class FailedDecline: FeedActions {
        var beforeFailure: (() -> Void)?
        var calls = 0
        func decline(_ item: FeedItem, question: AgentQuestion) async throws {
            calls += 1
            beforeFailure?()
            throw URLError(.networkConnectionLost)
        }
        func refresh() async throws {}
        func answer(_ item: FeedItem, question: AgentQuestion, with answer: AgentQuestionAnswer) async throws { Issue.record("Unexpected answer") }
        func respond(_ item: FeedItem, request: ACPPermissionRequest, option: ACPPermissionOption) async throws { Issue.record("Unexpected permission") }
        func message(for error: any Error) -> String { "Failed" }
    }

    @Test func watchClosureWinsOnEitherSideOfAFailedDecline() async throws {
        for watchFirst in [false, true] {
            let first = ask("async")
            let second = first.replacingOccurrences(of: #""p""#, with: #""other""#)
            let page = #"""
            {"events":[
              {"sessionId":"s","seq":1,"dir":"mux","kind":"permission_request","msg":\#(first)},
              {"sessionId":"s","seq":2,"dir":"mux","kind":"permission_request","msg":\#(second)},
              {"sessionId":"s","seq":3,"dir":"mux","kind":"permission_decision","msg":{"permissionId":"p","outcome":{"outcome":"selected","optionId":"skip"}}},
              {"sessionId":"s","seq":4,"dir":"mux","kind":"permission_decision","msg":{"permissionId":"other","outcome":{"outcome":"cancelled"}}}]}
            """#
            let log = CommandLog()
            let mac = MockMacLink { _, data in
                guard let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let method = rpc["method"] as? String, let id = rpc["id"] else { return [] }
                func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
                switch method {
                case "initialize": return [reply(#"{"protocolVersion":1}"#)]
                case "_acpmux/events":
                    let params = rpc["params"] as? [String: Any]
                    log.append(method, nil)
                    #expect(params?["beforeSeq"] as? Int == 5)
                    #expect(params?["limit"] as? Int == 64)
                    #expect(params?["maxBytes"] as? Int == 131072)
                    return [reply(page)]
                case "_acpmux/permission_respond": Issue.record("Unexpected reply"); return [reply("{}")]
                default: return [reply(#"{"sessions":[]}"#)]
                }
            }
            let hub = AcpmuxHub()
            await hub.bind(try await mac.openChannel(service: "acpmux", args: [:]))
            let store = FeedStore(items: [])
            let feed = LiveFeed(store: store, hub: hub, place: { _ in nil })
            let actions = FailedDecline()
            store.actions = actions
            for (id, request) in [("p", first), ("other", second)] {
                let msg = try JSONDecoder().decode(JSONValue.self, from: Data(request.utf8))
                feed.handle(.permissionPending(sessionID: "s", permissionID: id, request: try #require(msg["request"])), sessions: [:])
            }
            let permission: JSONValue = .object([
                "toolCall": .object(["toolCallId": .string("read"), "kind": .string("read"), "title": .string("Read")]),
                "options": .array([.object(["optionId": .string("skip"), "kind": .string("reject_once"), "name": .string("Deny")])]),
            ])
            feed.handle(.permissionPending(sessionID: "s", permissionID: "tool", request: permission), sessions: [:])
            #expect(store.item(id: "ask-tool")?.needsYou == true)
            let row = try #require(AcpmuxSession(.object(["sessionId": .string("s"), "lastSeq": .number(4)])))
            let close = { @MainActor in feed.handle(.sessionChanged(row, recordKind: "permission_decision", seq: 4), sessions: [:]) }
            if watchFirst { actions.beforeFailure = close }
            store.decline("ask-p")
            if !watchFirst {
                try await waitUntil("the failed decline") { store.item(id: "ask-p")?.error != nil }
                #expect(store.item(id: "ask-p")?.needsYou == true)
                close()
            }
            try await waitUntil("the second question's decision") { store.item(id: "ask-other")?.resolution == "Cancelled" }
            close()
            let item = try #require(store.item(id: "ask-p"))
            guard case .question(let question) = item.kind else { Issue.record("Missing question"); return }
            #expect(question.state == .skipped)
            #expect(!item.needsYou && item.error == nil)
            #expect(feed.waitingFor.isEmpty)
            #expect(store.item(id: "ask-tool")?.resolution == "Answered")
            #expect(actions.calls == 1 && log.count == 1)
        }
    }

    @Test func ambiguousOrInexactSkipNeverGetsASkipReceipt() throws {
        let reject = #"{"optionId":"skip","kind":"reject_once"}"#
        let answer = #"{"optionId":"answer","kind":"allow_once"}"#
        let allowSkip = #"{"optionId":"skip","kind":"allow_once"}"#
        for options in [
            [allowSkip, reject],
            [answer, reject, allowSkip],
            [answer, #"{"optionId":"skip","kind":"allow_always"}"#, reject],
            [answer, reject, reject],
            [answer, reject, #"{"optionId":"skip"}"#],
            [answer, #"{"optionId":" skip ","kind":"reject_once"}"#],
        ] {
            let request = ask("async").replacingOccurrences(of: answer + "," + reject, with: options.joined(separator: ","))
            let source = Source()
            let chat = AgentChatStore(source: source)
            try apply("user_message", #"{"turnId":"t","text":"Plan"}"#, to: chat)
            try apply("permission_request", request, to: chat)
            let pending = try #require(chat.pendingQuestion)
            #expect(pending.source.async == true)
            #expect(pending.declineReply()?.optionId == "skip")
            try apply("permission_decision", #"{"permissionId":"p","outcome":{"outcome":"selected","optionId":"skip"}}"#, to: chat)
            #expect(chat.turns.last?.question("p")?.state == .cancelled)
            #expect(source.sent.isEmpty)

            let msg = try JSONDecoder().decode(JSONValue.self, from: Data(request.utf8))
            let store = FeedStore(items: [], answersLocally: true)
            let feed = LiveFeed(store: store, hub: nil, place: { _ in nil })
            feed.handle(.permissionPending(sessionID: "s", permissionID: "p", request: try #require(msg["request"])), sessions: [:])
            store.decline("ask-p")
            guard case .question(let question) = store.item(id: "ask-p")?.kind else { Issue.record("Missing question"); return }
            #expect(question.state == .cancelled)

            let remote = FeedStore(items: [])
            let other = LiveFeed(store: remote, hub: nil, place: { _ in nil })
            other.handle(.permissionPending(sessionID: "s", permissionID: "p", request: try #require(msg["request"])), sessions: [:])
            let row = try #require(AcpmuxSession(.object(["sessionId": .string("s"), "lastSeq": .number(2)])))
            other.handle(.sessionsRead([row]), sessions: [:])
            let item = try #require(remote.item(id: "ask-p"))
            #expect(item.resolution == "Resolved")
            #expect(!item.needsYou)
        }
    }
}

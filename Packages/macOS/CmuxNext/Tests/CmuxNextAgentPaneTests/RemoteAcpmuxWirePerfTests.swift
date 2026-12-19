import Foundation
import CmuxNextCompat
import Testing
@testable import CmuxNextAgentPane

@Suite(.timeLimit(.minutes(2))) struct RemoteAcpmuxWirePerfTests {
    // MARK: - Legacy Reference Oracles (pre-change behavior)

    private static func legacyNotify(_ method: String, _ params: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": method, "params": params]))
            ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private static func legacyPushRecord(_ data: Data, checkFirstToken: Bool) -> (frame: String, isFirstToken: Bool)? {
        guard let record = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let frame = legacyNotify("_acpmux/event", record)
        let isFirst = checkFirstToken && RemoteAcpmuxWire.isFirstToken(record)
        return (frame, isFirst)
    }

    private static func legacyWithMore(_ result: Data) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any],
              object["more"] == nil else { return result }
        object["more"] = object["hasMore"] ?? false
        return RemoteAcpmuxWire.json(object)
    }

    private static func legacyAttach(_ result: Data, checkFirstToken: Bool) -> (sessionId: String?, hasFirstToken: Bool) {
        let object = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any] ?? [:]
        let summary = object["session"] as? [String: Any]
        var first = false
        if checkFirstToken, let events = object["events"] as? [Any] {
            first = events.contains(where: RemoteAcpmuxWire.isFirstToken)
        }
        return (summary?["sessionId"] as? String, first)
    }

    private static func sameJSON(_ lhs: Data, _ rhs: Data) -> Bool {
        let left = try? JSONSerialization.jsonObject(with: lhs)
        let right = try? JSONSerialization.jsonObject(with: rhs)
        if left == nil && right == nil { return true }
        guard let leftObj = left as? NSObject, let rightObj = right as? NSObject else { return false }
        return leftObj == rightObj
    }

    // MARK: - Exhaustive Parity Tests

    @Test func recordAndWithMoreMatchLegacyAcrossEdgeCases() throws {
        var cases: [Data] = [
            Data(#"{}"#.utf8),
            Data(#"[]"#.utf8),
            Data(#"{"sessionId":"acp_1","kind":"agent_message_chunk","text":"hello — “world” ✓ 🚀 \n\t\"\\\/ \u0041 \uD83D\uDE00"}"#.utf8),
            Data(#"{"sessionId":"acp_1","kind":"agent\u005fmessage_chunk"}"#.utf8),
            Data(#"{"\u006bind":"agent_thought_chunk"}"#.utf8),
            Data(#"{"kind":"agent_message_chunk","kind":"tool_call"}"#.utf8),
            Data(#"{"kind":"tool_call","kind":"agent_thought_chunk"}"#.utf8),
            Data(#"{"kind":"user_message_chunk","seq":42,"num":-0.125e+10,"zero":0,"neg":-0.0}"#.utf8),
            Data(#"{"kind":123,"a":[true,false,null,{},[]]}"#.utf8),
            Data(#"  { "hasMore" : true , "events" : [ {"kind":"tool_call"} ] }  "#.utf8),
            Data(#"{"hasMore":false,"more":true,"events":[]}"#.utf8),
            Data(#"{"hasMore":null,"events":[]}"#.utf8),
            Data(#"{"more":null,"hasMore":true}"#.utf8),
            Data(#"{"\u006dore":true,"hasMore":false}"#.utf8),
            Data(#"{"hasMore":true,"hasMore":false}"#.utf8),
            Data(#"{"trailing": 1,}"#.utf8),
            Data(#"[1, 2,]"#.utf8),
            Data(#"{"huge": 1e9999}"#.utf8),
            Data(#"{"big": "#.utf8 + Data(repeating: 0x39, count: 350) + Data(#"}"#.utf8)),
            // Deep nesting (> 64 levels) triggers fallback cleanly.
            Data((String(repeating: "{\"a\":", count: 70) + "1" + String(repeating: "}", count: 70)).utf8),
            // UTF-8 BOM triggers fallback cleanly.
            Data([0xEF, 0xBB, 0xBF]) + Data(#"{"kind":"agent_message_chunk","hasMore":true}"#.utf8),
            // Malformed inputs.
            Data(),
            Data("   \n\t ".utf8),
            Data("not json".utf8),
            Data(#"{"unterminated": "abc"#.utf8),
            Data(#"{"bad_escape": "\q"}"#.utf8),
            Data(#"{"lone_high": "\uD800"}"#.utf8),
            Data(#"{"lone_low": "\uDC00"}"#.utf8),
            Data(#"{"bad_pair": "\uD800\u0041"}"#.utf8),
            Data((#"{"raw_ctrl": "a"# + "\u{0007}" + #"b"}"#).utf8),
            Data(#"123"#.utf8),
            Data(#""bare string""#.utf8),
            Data(#"true"#.utf8),
            Data(#"null"#.utf8),
            Data(#"{"ok":1} trailing"#.utf8),
            Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xFF, 0x22, 0x7D]), // invalid UTF-8 byte
            Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xC0, 0xAF, 0x22, 0x7D]), // overlong UTF-8
            Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xED, 0xA0, 0x80, 0x22, 0x7D]), // UTF-8 surrogate
        ]
        // Also test a non-zero startIndex Data slice.
        let padded = Data("PREFIX".utf8) + Data(#"{"sessionId":"acp_1","kind":"agent_message_chunk","hasMore":true}"#.utf8)
        cases.append(padded.dropFirst(6))

        for (index, payload) in cases.enumerated() {
            for checkFirst in [false, true] {
                let expected = Self.legacyPushRecord(payload, checkFirstToken: checkFirst)
                let actual: (frame: String, isFirstToken: Bool)?
                switch RemoteAcpmuxJSON.validateRecord(payload, checkFirstToken: checkFirst) {
                case .raw(let range, let isFirst):
                    actual = (RemoteAcpmuxJSON.notifyFrame(method: "_acpmux/event", params: payload, range: range), isFirst)
                case .fallback:
                    actual = Self.legacyPushRecord(payload, checkFirstToken: checkFirst)
                case .invalid:
                    actual = nil
                }
                #expect((expected == nil) == (actual == nil), "record nil mismatch at case \(index) checkFirst=\(checkFirst)")
                if let expected, let actual {
                    #expect(expected.isFirstToken == actual.isFirstToken, "firstToken mismatch at case \(index)")
                    #expect(Self.sameJSON(Data(expected.frame.utf8), Data(actual.frame.utf8)), "record JSON mismatch at case \(index)")
                }
            }

            let legacyMore = Self.legacyWithMore(payload)
            let fastMore = RemoteAcpmuxWire.withMore(payload)
            #expect(Self.sameJSON(legacyMore, fastMore), "withMore JSON mismatch at case \(index)")
        }
    }

    @Test func attachAndEventsFirstTokenMatchLegacy() {
        let payloads: [Data] = [
            Data(#"{"session":{"sessionId":"acp_1","title":"Hello"},"events":[{"kind":"user_message_chunk"},{"kind":"tool_call"}],"hasMore":false}"#.utf8),
            Data(#"{"session":{"sessionId":"acp_1"},"events":[{"kind":"user_message_chunk"},{"kind":"agent_message_chunk"}],"hasMore":true}"#.utf8),
            Data(#"{"session":{"sessionId":"acp_1"},"events":[123,null,{"kind":"agent_thought_chunk"}]}"#.utf8),
            Data(#"{"session":{"sessionId":"acp_1"},"events":[{"kind":"agent\u005fmessage_chunk"}]}"#.utf8),
            Data(#"{"session":null,"events":[]}"#.utf8),
            Data(#"{"events":[{"kind":"agent_message_chunk"}]}"#.utf8),
            Data("not json".utf8),
            (Data("XX".utf8) + Data(#"{"session":{"sessionId":"acp_slice"},"events":[{"kind":"agent_thought_chunk"}]}"#.utf8)).dropFirst(2),
        ]

        for (index, payload) in payloads.enumerated() {
            for checkFirst in [false, true] {
                let expected = Self.legacyAttach(payload, checkFirstToken: checkFirst)
                let actual: (sessionId: String?, hasFirstToken: Bool)
                switch RemoteAcpmuxJSON.extractAttach(payload, checkFirstToken: checkFirst) {
                case .scanned(let sessionRange, let hasFirst):
                    let summary: [String: Any]?
                    if let sessionRange {
                        let lo = payload.startIndex + sessionRange.lowerBound
                        summary = (try? JSONSerialization.jsonObject(with: payload[lo..<(lo + sessionRange.count)])) as? [String: Any]
                    } else {
                        summary = nil
                    }
                    actual = (summary?["sessionId"] as? String, hasFirst)
                case .fallback:
                    actual = Self.legacyAttach(payload, checkFirstToken: checkFirst)
                case .invalid:
                    actual = (nil, false)
                }
                #expect(expected.sessionId == actual.sessionId, "attach sessionId mismatch at case \(index)")
                #expect(expected.hasFirstToken == actual.hasFirstToken, "attach firstToken mismatch at case \(index)")
            }
        }
    }

    @Test func presenceAndChangedScannersMatchLegacy() {
        let presenceGood = Data(#"{"sessionId":"acp_1","participants":[{"id":"u1","typing":true}]}"#.utf8)
        if case .raw(_, let sessionId) = RemoteAcpmuxJSON.scanPresence(presenceGood) {
            #expect(sessionId == "acp_1")
        } else {
            Issue.record("expected raw presence scan")
        }

        let presenceEscaped = Data(#"{"sessionId":"acp\u005f1","participants":[]}"#.utf8)
        #expect(RemoteAcpmuxJSON.scanPresence(presenceEscaped) == .fallback)
        #expect(RemoteAcpmuxJSON.scanPresence(Data("[]".utf8)) == .invalid)

        let changedGood = Data(#"{"sessionId":"acp_1","kind":"updated","session":{"sessionId":"acp_1","title":"Fast","startedBy":"p0"}}"#.utf8)
        if case .raw(_, let id, let sessionRange) = RemoteAcpmuxJSON.scanChanged(changedGood) {
            #expect(id == "acp_1")
            #expect(sessionRange != nil)
        } else {
            Issue.record("expected raw changed scan")
        }

        let changedArray = Data(#"[{"sessionId":"acp_1"}]"#.utf8)
        if case .raw(_, let id, let sessionRange) = RemoteAcpmuxJSON.scanChanged(changedArray) {
            #expect(id == nil)
            #expect(sessionRange == nil)
        } else {
            Issue.record("expected raw array changed scan")
        }
    }

    // MARK: - End-to-End Wire Behavior & Milestone Tests

    nonisolated final class FakeClient: AgentSessionRemoteClient {
        let handler = Mutex<(@Sendable (AgentSessionRemoteEvent) -> Void)?>(nil)
        let attachPayload: Data
        let eventsPayload: Data
        let promptedTexts = Mutex<[String]>([])
        let promptedContents = Mutex<[Data]>([])
        let isReadOnly = false

        init(attachPayload: Data, eventsPayload: Data) {
            self.attachPayload = attachPayload
            self.eventsPayload = eventsPayload
        }

        func attach(_ page: AgentSessionPage, events handler: @escaping @Sendable (AgentSessionRemoteEvent) -> Void) async throws -> Data {
            self.handler.withLock { $0 = handler }
            return attachPayload
        }

        func events(_ page: AgentSessionPage) async throws -> Data { eventsPayload }

        func prompt(id: String, text: String) async throws -> Data {
            promptedTexts.withLock { $0.append(text) }
            return Data(#"{"turn_id":"t1","queued":false}"#.utf8)
        }

        func prompt(id: String, content: Data) async throws -> Data {
            promptedContents.withLock { $0.append(content) }
            return Data(#"{"turn_id":"t2","queued":false}"#.utf8)
        }

        func cancel() async throws {}
        func permission(id: String, option: String, answers: Data?, annotations: Data?, decisionNonce: String?, personDecision: String?) async throws {}
        func detach() async {}
        func close() async {}
        func push(_ event: AgentSessionRemoteEvent) { handler.withLock { $0 }?(event) }
    }

    @Test func endToEndWireHandlesPushesMilestonesWithMoreAndPlainPrompts() async throws {
        let milestones = Mutex<[String]>([])
        let frames = Mutex<[String]>([])
        let notedTitles = Mutex<[String]>([])
        let attachData = Data(#"{"session":{"sessionId":"acp_1","title":"Initial"},"events":[],"hasMore":true,"lastSeq":1}"#.utf8)
        let eventsData = Data(#"{"events":[{"seq":1,"kind":"user_message_chunk"}],"hasMore":true,"lastSeq":1}"#.utf8)
        let client = FakeClient(attachPayload: attachData, eventsPayload: eventsData)
        let wire = RemoteAcpmuxWire(
            start: { _, _, _ in (client: client, session: "acp_1", surface: 1) },
            host: "install:perf-test",
            milestone: { step in milestones.withLock { $0.append(step) } },
            chatNoted: { summary, _ in
                if let title = summary["title"] as? String { notedTitles.withLock { $0.append(title) } }
            }
        )
        try await wire.open(onFrame: { frame in frames.withLock { $0.append(frame) } }, onClose: { _, _ in })
        // Start session so the wire binds `client` and owes `"first token"`.
        wire.send(#"{"jsonrpc":"2.0","id":0,"method":"session/new","params":{"cwd":"/tmp"}}"#) { _ in }
        for _ in 0..<400 {
            if frames.withLock({ $0.count >= 1 }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Attach + events page
        wire.send(#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/attach","params":{"sessionId":"acp_1"}}"#) { _ in }
        wire.send(#"{"jsonrpc":"2.0","id":2,"method":"_acpmux/events","params":{"sessionId":"acp_1"}}"#) { _ in }
        // Plain text prompt skips content encoding; rich prompt encodes content
        wire.send(#"{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"acp_1","prompt":[{"type":"text","text":"hello"}]}}"#) { _ in }
        wire.send(#"{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":"acp_1","prompt":[{"type":"text","text":"hi"},{"type":"image","data":"AA"}]}}"#) { _ in }

        for _ in 0..<400 {
            let count = frames.withLock { $0.count }
            if count >= 5 && client.handler.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Push malformed (dropped), non-first-token, first-token, permission, changed, presence (wrong + right session)
        client.push(.record(Data("malformed".utf8)))
        client.push(.record(Data(#"{"seq":2,"kind":"tool_call","title":"ls"}"#.utf8)))
        client.push(.record(Data(#"{"seq":3,"kind":"agent_message_chunk","text":"ok"}"#.utf8)))
        client.push(.permission(Data("not-json".utf8)))
        client.push(.permission(Data(#"{"permissionId":"p1","sessionId":"acp_1"}"#.utf8)))
        client.push(.changed(Data(#"{"sessionId":"acp_1","kind":"updated","session":{"sessionId":"acp_1","title":"Updated"}}"#.utf8)))
        client.push(.presence(Data(#"{"sessionId":"other","participants":[]}"#.utf8)))
        client.push(.presence(Data(#"{"sessionId":"acp_1","participants":[]}"#.utf8)))

        for _ in 0..<400 {
            if notedTitles.withLock({ $0.count >= 2 }) && milestones.withLock({ $0.contains("first token") }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        let decoded = frames.withLock { $0 }.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let eventsReply = decoded.first { $0["id"] as? Int == 2 }
        let eventsResult = try #require(eventsReply?["result"] as? [String: Any])
        #expect(eventsResult["more"] as? Bool == true)
        #expect(decoded.filter { $0["method"] as? String == "_acpmux/event" }.count == 2)
        #expect(decoded.filter { $0["method"] as? String == "_acpmux/permission_pending" }.count == 1)
        #expect(decoded.filter { $0["method"] as? String == "_acpmux/session_changed" }.count == 1)
        #expect(decoded.filter { $0["method"] as? String == "_acpmux/presence" }.count == 1)
        #expect(milestones.withLock { $0.filter { $0 == "first token" }.count } == 1)
        #expect(notedTitles.withLock { $0 } == ["Initial", "Updated"])
        #expect(client.promptedTexts.withLock { $0 } == ["hello"])
        #expect(client.promptedContents.withLock { $0.count } == 1)
    }

    @MainActor @Test func notePairsMatchesLegacyNoteSemantics() {
        let summaries: [[String: Any]] = [
            ["sessionId": "c1", "startedBy": "p1", "title": "Child 1"],
            ["sessionId": "c2", "spawnedBy": "p2", "title": "Child 2"],
            ["sessionId": "c3", "startedBy": "p3", "spawnedBy": "p_ignored"],
            ["sessionId": "self", "startedBy": "self"],
            ["sessionId": "", "startedBy": "p1"],
            ["sessionId": "orphan"],
        ]
        let viaNote = RemoteAgentSessionLinks()
        viaNote.note(summaries, host: "h1")
        viaNote.note([], host: "h_empty")

        let viaPairs = RemoteAgentSessionLinks()
        viaPairs.notePairs(RemoteAgentSessionLinks.pairs(from: summaries), host: "h1")
        viaPairs.notePairs(RemoteAgentSessionLinks.pairs(from: []), host: "h_empty")

        #expect(viaPairs.parentsByHost == viaNote.parentsByHost)
        #expect(viaPairs.parent(of: "c1", host: "h1") == "p1")
        #expect(viaPairs.parent(of: "c2", host: "h1") == "p2")
        #expect(viaPairs.parent(of: "c3", host: "h1") == "p3")
        #expect(viaPairs.parent(of: "self", host: "h1") == nil)
        #expect(viaPairs.parentsByHost["h_empty"] == [:])
    }

    // MARK: - Before / After Benchmark

    @Test func remoteWireHotPathBenchmark() async throws {
        let rec2k = Data((#"{"sessionId":"acp_1","seq":1042,"kind":"agent_message_chunk","text":""#
            + String(repeating: "The quick brown fox jumps over the lazy dog — “code” ✓\\n", count: 35) + #""}"#).utf8)
        let rec20k = Data((#"{"sessionId":"acp_1","seq":1043,"kind":"tool_call_update","content":{"text":""#
            + String(repeating: "diff --git a/src/file.swift b/src/file.swift\\n+    let value = compute(x)\\n", count: 280) + #""}}"#).utf8)

        var evs: [String] = []
        evs.reserveCapacity(400)
        for i in 0..<400 {
            let body = String(repeating: "line \(i): implement streaming zero-copy framing — ✓\\n", count: 95)
            evs.append(#"{"sessionId":"acp_1","seq":\#(i),"kind":"tool_call_update","payload":{"text":""# + body + #""}}"#)
        }
        let eventsPage2MB = Data((#"{"events":["# + evs.joined(separator: ",") + #"],"hasMore":true,"lastSeq":400}"#).utf8)
        let attachPage2MB = Data((#"{"session":{"sessionId":"acp_1","title":"Optimize remote framing","titleSource":"generated","indicator":"working","unread":false},"events":["#
            + evs.joined(separator: ",") + #"],"hasMore":true,"lastSeq":400}"#).utf8)

        let delivered = Mutex<Int>(0)
        let client = FakeClient(attachPayload: attachPage2MB, eventsPayload: eventsPage2MB)
        let wire = RemoteAcpmuxWire(client: client, session: "acp_1")
        try await wire.open(onFrame: { _ in delivered.withLock { $0 += 1 } }, onClose: { _, _ in })

        func bench(_ label: String, iters: Int, legacy: () -> Void, fast: () -> Void) {
            legacy(); fast()
            let clock = ContinuousClock()
            var legRuns: [Duration] = []
            var fastRuns: [Duration] = []
            for _ in 0..<3 {
                let t0 = clock.now
                for _ in 0..<iters { legacy() }
                legRuns.append(t0.duration(to: clock.now))
                let t1 = clock.now
                for _ in 0..<iters { fast() }
                fastRuns.append(t1.duration(to: clock.now))
            }
            let lMed = legRuns.sorted()[1]
            let fMed = fastRuns.sorted()[1]
            let lMs = Double(lMed.components.seconds) * 1000.0 + Double(lMed.components.attoseconds) / 1e15
            let fMs = Double(fMed.components.seconds) * 1000.0 + Double(fMed.components.attoseconds) / 1e15
            print("REMOTE-WIRE-BENCH \(label): legacy=\(String(format: "%.2f", lMs))ms fast=\(String(format: "%.2f", fMs))ms speedup=\(String(format: "%.2f", lMs / max(fMs, 0.0001)))x")
        }

        bench("pushed_record_2kb_x500", iters: 500,
              legacy: { _ = Self.legacyPushRecord(rec2k, checkFirstToken: false) },
              fast: { wire.pushed(.record(rec2k)) })

        bench("pushed_record_20kb_x200", iters: 200,
              legacy: { _ = Self.legacyPushRecord(rec20k, checkFirstToken: false) },
              fast: { wire.pushed(.record(rec20k)) })

        bench("withMore_2mb_x5", iters: 5,
              legacy: { _ = Self.legacyWithMore(eventsPage2MB) },
              fast: { _ = RemoteAcpmuxWire.withMore(eventsPage2MB) })

        bench("attach_extract_2mb_x5", iters: 5,
              legacy: { _ = Self.legacyAttach(attachPage2MB, checkFirstToken: false) },
              fast: { _ = RemoteAcpmuxJSON.extractAttach(attachPage2MB, checkFirstToken: false) })

        #expect(delivered.withLock { $0 } > 0)
    }
}

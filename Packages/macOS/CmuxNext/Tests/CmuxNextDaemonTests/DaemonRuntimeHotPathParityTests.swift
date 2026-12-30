import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

@Suite struct DaemonRuntimeHotPathParityTests {
    private static func jsonEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard let a = try? JSONSerialization.jsonObject(with: lhs, options: [.fragmentsAllowed]),
              let b = try? JSONSerialization.jsonObject(with: rhs, options: [.fragmentsAllowed]) else {
            return false
        }
        return NSDictionary(dictionary: ["v": a]).isEqual(to: ["v": b])
    }

    @Test func replyScannerMatchesEnvelopeDecoderAcrossV1V2AndEdgeCases() throws {
        let decoder = JSONDecoder()
        let okCases: [String] = [
            #"{"id":1,"ok":true,"data":{}}"#,
            #"{"id":42,"ok":true,"data":{"lines_written_before_read":99,"workspaces":[{"id":1,"title":"日本語 \u2014 \uD83D\uDE80"}]}}"#,
            #"{"id":18446744073709551615,"ok":true,"data":{"lines_written_before_read":0}}"#,
            #"{"protocol":"cmux.protocol/2","type":"response","id":"777","ok":true,"result":{"items":[1,2,3]}}"#,
            #"{"ok":true,"data":{"lines_written_before_read":null}}"#,
            #"{"id":5,"ok":true,"data":{"lines_written_before_read":"bad"}}"#,
            #"{"id":6,"ok":true,"data":[1,2,3]}"#,
            #"{"id":7,"ok":true,"data":null}"#,
            #"{"id":"not-a-number","ok":true,"data":{}}"#,
            #"{"id":null,"ok":true,"data":{}}"#,
            #"{"id":8,"ok":true,"event":null,"type":null,"data":{"lines_written_before_read":12}}"#,
        ]
        for raw in okCases {
            let line = Data(raw.utf8)
            let env = try decoder.decode(LineTransport.Envelope.self, from: line)
            let fast = try #require(LineTransportReplyScanner.scan(line), "expected fast path for: \(raw)")
            #expect(fast.id == env.id, "id mismatch for: \(raw)")
            #expect(fast.linesWrittenBeforeRead == env.linesWrittenBeforeRead, "barrier mismatch for: \(raw)")
        }
        let fallbackCases: [String] = [
            #"{"id":1,"ok":false,"error":"nope"}"#,
            #"{"event":"title-changed","surface":1,"title":"hi"}"#,
            #"{"type":"stream_item","stream_id":"s1","ok":true}"#,
            #"{"type":"stream_end","stream_id":"s1","ok":true}"#,
            #"{"type":"refused","code":"server.busy","ok":true}"#,
            #"{"id":1,"id":2,"ok":true,"data":{}}"#,
            #"{"id":1,"ok":true,"ok":true,"data":{}}"#,
            #"{"id":1,"ok":true,"data":{"a":"\uD800"}}"#,
            #"{"id":1,"ok":true,"data":{"broken""#,
            #"{}"#,
        ]
        for raw in fallbackCases {
            #expect(LineTransportReplyScanner.scan(Data(raw.utf8)) == nil, "expected fallback for: \(raw)")
        }
    }

    @Test func routeScannerAcceptsValidUnicodeEscapesAndRejectsLoneSurrogates() {
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"title-changed","title":"hi \u001b[31m \u2014 \uD83D\uDE80"}"#.utf8)) == .event("title-changed"))
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","a":"\uD800"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","a":"\uDC00"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","a":"\uD800\u0041"}"#.utf8)) == nil)
    }

    @Test func agentSessionWireScannerMatchesJSONSerialization() {
        let surfaceLines: [String] = [
            #"{"event":"agent-session-record","surface":42,"record":{"text":"hello \u2014 \uD83D\uDE80"}}"#,
            #"{"surface":0}"#,
            #"{"surface":18446744073709551615,"nested":[1,2,{"k":"v"}]}"#,
            #"{"surface":null}"#,
            #"{"surface":"42"}"#,
            #"{"surface":true}"#,
            #"{"surface":12.7}"#,
            #"{"surface":-1}"#,
            #"{"surface":1,"surface":2}"#,
            #"{"other":9}"#,
            #"not-json"#,
        ]
        for raw in surfaceLines {
            let data = Data(raw.utf8)
            let expected = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["surface"]
                .flatMap { ($0 as? NSNumber)?.uint64Value }
            #expect(AgentSessionWireScanner.surface(of: data) == expected, "surface mismatch for: \(raw)")
        }

        let dataLines: [String] = [
            #"{"id":1,"ok":true,"data":{"records":[{"seq":1,"text":"a/b \uD83D\uDE80"}],"more":false}}"#,
            #"{"id":2,"ok":true,"data":[1,"two",{"three":true}]}"#,
            #"{"id":3,"ok":true,"data":{}}"#,
            #"{"id":4,"ok":true,"data":[]}"#,
            #"{"id":5,"ok":true,"data":null}"#,
            #"{"id":6,"ok":true,"data":"primitive"}"#,
            #"{"id":7,"ok":true,"data":123}"#,
            #"{"id":8,"ok":true}"#,
            #"{"id":9,"ok":true,"data":{"a":1},"data":{"b":2}}"#,
            #"{"id":10,"ok":true,"data":{"broken""#,
        ]
        for raw in dataLines {
            let line = Data(raw.utf8)
            let expected: Data = {
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let d = object["data"], JSONSerialization.isValidJSONObject(d),
                      let enc = try? JSONSerialization.data(withJSONObject: d) else { return Data("{}".utf8) }
                return enc
            }()
            let actual = AgentSessionWireScanner.data(of: line)
            #expect(Self.jsonEqual(actual, expected), "data mismatch for: \(raw)")
        }

        let restartLines = [
            #"{"restart":"required","other":1}"#,
            #"{"restart":"line1\nline2 \u2014 \uD83D\uDE80"}"#,
            #"{"restart":null}"#,
            #"{"restart":42}"#,
            #"{}"#,
            #"invalid"#,
        ]
        for raw in restartLines {
            let data = Data(raw.utf8)
            let expected = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["restart"] as? String
            #expect(AgentSessionWireScanner.stringField("restart", in: data) == expected, "restart mismatch for: \(raw)")
        }
    }

    @Test func daemonEventFastDecoderMatchesReferenceAcrossEvents() {
        let cases: [(String, String, DaemonEvent)] = [
            ("personal-changed", #"{}"#, .personalChanged),
            ("daemon-shutdown", #"{}"#, .daemonShutdown),
            ("title-changed", #"{"event":"title-changed","surface":7,"text":"Run \"tests\" \u2014 \uD83D\uDE80","activity":"working"}"#,
             .titleChanged(surface: 7, title: "Run \"tests\" — 🚀", activity: .working)),
            ("title-changed", #"{"event":"title-changed","surface":7,"title":"fallback"}"#,
             .titleChanged(surface: 7, title: "fallback", activity: nil)),
            ("scroll-changed", #"{"event":"scroll-changed","surface":9,"offset":1234,"at_bottom":false}"#,
             .scrollChanged(surface: 9, offset: 1234, atBottom: false)),
            ("surface-resized", #"{"event":"surface-resized","surface":3,"cols":120,"rows":40}"#,
             .surfaceResized(surface: 3, size: CellSize(cols: 120, rows: 40))),
            ("surface-exited", #"{"event":"surface-exited","surface":55}"#, .surfaceExited(surface: 55)),
            ("bell", #"{"event":"bell","surface":8}"#, .bell(surface: 8)),
            ("terminal-registry-changed", #"{"event":"terminal-registry-changed","terminal_revision":77}"#,
             .terminalRegistryChanged(revision: 77)),
            ("tree-changed", #"{"event":"tree-changed","transaction":"tx-1"}"#,
             .treeChanged(transaction: ClientTransactionID(rawValue: "tx-1"))),
            ("tree-changed", #"{"event":"tree-changed","transaction":999}"#,
             .treeChanged(transaction: ClientTransactionID(rawValue: "999"))),
            ("tree-changed", #"{"event":"tree-changed"}"#, .treeChanged(transaction: nil)),
            ("keybindings-changed", #"{"event":"keybindings-changed","revision":11}"#, .keybindingsChanged(revision: 11)),
            ("bookmarks-changed", #"{"event":"bookmarks-changed","browser_profile_id":"default","bookmarks_revision":5}"#,
             .bookmarksChanged(browserProfileID: "default", revision: 5)),
            ("bookmarks-changed", #"{"event":"bookmarks-changed","browser_profile_id":"default"}"#,
             .bookmarksChanged(browserProfileID: "default", revision: 0)),
            ("history-changed", #"{"event":"history-changed","revision":3,"kinds":["a","b"]}"#,
             .historyChanged(revision: 3, kinds: ["a", "b"])),
            ("agent-session-share-changed", #"{"event":"agent-session-share-changed","session":"s_1"}"#,
             .agentSessionShareChanged(session: "s_1")),
            ("terminal-clipboard-read-cancelled", #"{"event":"terminal-clipboard-read-cancelled","request_id":"r_9"}"#,
             .terminalClipboardReadCancelled(requestID: "r_9")),
            ("overflow", #"{"event":"overflow","error":"lagged"}"#, .overflow("lagged")),
            ("overflow", #"{"event":"overflow"}"#, .overflow("overflow")),
            ("screen-device-changed", #"{"event":"screen-device-changed","screen_device_id":"11111111-2222-3333-4444-555555555555"}"#,
             .screenDeviceChanged("11111111-2222-3333-4444-555555555555")),
            ("screen-device-changed", #"{"event":"screen-device-changed","screen_device_id":null}"#,
             .screenDeviceChanged(nil)),
            ("agent-presence-changed",
             #"{"event":"agent-presence-changed","surface":12,"activity":"computer_use","agent":"claude","session":"s","tool":"bash","path":"/tmp/a.swift","line":42,"updated_at_ms":1700000}"#,
             .agentPresenceChanged(AgentPresence(surface: 12, activity: .computerUse, agent: "claude", session: "s",
                                                 tool: "bash", path: "/tmp/a.swift", line: 42, updatedAtMs: 1700000))),
            ("agent-presence-changed",
             #"{"event":"agent-presence-changed","surface":12,"activity":"future_kind"}"#,
             .agentPresenceChanged(AgentPresence(surface: 12, activity: .thinking))),
        ]
        for (name, raw, expected) in cases {
            let data = Data(raw.utf8)
            let fast = DaemonEventFastDecoder.decode(name: name, line: data)
            #expect(fast == expected, "fast decoder mismatch for \(name): \(raw)")
            #expect(DaemonEvent.decode(name: name, line: data) == expected, "DaemonEvent.decode mismatch for \(name)")
        }
        // Invalid screen-device-changed (missing key or non-UUID) must produce .unknown, matching JSONDecoder.
        if case .unknown(let name, _) = DaemonEvent.decode(name: "screen-device-changed", line: Data(#"{}"#.utf8)) {
            #expect(name == "screen-device-changed")
        } else {
            Issue.record("missing screen_device_id must decode as .unknown")
        }
        if case .unknown(let name, _) = DaemonEvent.decode(name: "screen-device-changed", line: Data(#"{"screen_device_id":"not-a-uuid"}"#.utf8)) {
            #expect(name == "screen-device-changed")
        } else {
            Issue.record("invalid UUID screen_device_id must decode as .unknown")
        }
    }

    @Test func revisionScannerMatchesScreenAndWorkspaceDeltaExpectations() {
        #expect(DaemonEventRevisionScanner.screenLayoutRevision(in: Data(#"{"entity":{"id":1,"layout_revision":42}}"#.utf8)) == .override(42))
        #expect(DaemonEventRevisionScanner.screenLayoutRevision(in: Data(#"{"entity":{"id":1}}"#.utf8)) == .override(nil))
        #expect(DaemonEventRevisionScanner.screenLayoutRevision(in: Data(#"{"entity":{"id":1,"layout_revision":"bad"}}"#.utf8)) == .noOverride)
        #expect(DaemonEventRevisionScanner.workspaceScreenLayoutRevisions(
            in: Data(#"{"entity":{"screens":[{"id":1,"layout_revision":10},{"id":2},{"id":3,"layout_revision":null}]}}"#.utf8)
        ) == .revisions([10, nil, nil]))
        #expect(DaemonEventRevisionScanner.workspaceScreenLayoutRevisions(
            in: Data(#"{"entity":{"screens":[{"id":1,"layout_revision":10},{"id":2,"layout_revision":"bad"}]}}"#.utf8)
        ) == .noOverride)
    }

    @Test func sessionJournalLineScannerExtractsCursorAndItem() throws {
        let itemLine = Data(#"{"type":"stream_item","stream_id":"s1","cursor":{"generation":"gen-1","revision":"42"},"item":{"kind":"turn","payload":{"n":1,"emoji":"\uD83D\uDE80"}}}"#.utf8)
        let parsed = try #require(SessionJournalLineScanner.scan(itemLine))
        #expect(parsed.type == "stream_item")
        #expect(parsed.generation == "gen-1")
        #expect(parsed.revision == 42)
        let expectedItem = Data(#"{"kind":"turn","payload":{"n":1,"emoji":"\uD83D\uDE80"}}"#.utf8)
        #expect(Self.jsonEqual(try #require(parsed.item), expectedItem))

        let endLine = Data(#"{"type":"stream_end","reason":"completed","cursor":{"generation":"gen-1"}}"#.utf8)
        let parsedEnd = try #require(SessionJournalLineScanner.scan(endLine))
        #expect(parsedEnd.type == "stream_end")
        #expect(parsedEnd.reason == "completed")
        #expect(parsedEnd.item == nil)
    }

    @Test func loopbackForwardWireEncodingAndDecodingMatchesFoundationByteForByte() throws {
        let payloads: [Data] = [
            Data(),
            Data([0xFF]),
            Data([0xFF, 0xFF]),
            Data([0xFF, 0xFF, 0xFF]), // base64 is "////" -> must escape `/` as `\/`
            Data((0..<256).map { UInt8($0) }),
            Data("hello world / loopback test".utf8),
        ]
        for (idx, payload) in payloads.enumerated() {
            let stream = UInt64(idx) * 1000 + 7
            let expectedData = try JSONSerialization.data(
                withJSONObject: ["cmd": "loopback-data", "stream": stream, "data": payload.base64EncodedString()],
                options: [.sortedKeys]
            )
            let actualData = LoopbackForwardLine.data(stream: stream, bytes: payload)
            #expect(actualData == expectedData, "loopback-data encoding mismatch for len=\(payload.count)")

            let decoded = LoopbackForwardEvent.decode(name: "loopback-data", line: actualData)
            #expect(decoded == .data(stream: stream, bytes: payload))
            let unescapedLine = Data(#"{"event":"loopback-data","stream":\#(stream),"data":"\#(payload.base64EncodedString())"}"#.utf8)
            #expect(LoopbackForwardEvent.decode(name: "loopback-data", line: unescapedLine) == .data(stream: stream, bytes: payload))
        }
        for bytes in [-5, 0, 1, 65536] {
            let expected = try JSONSerialization.data(
                withJSONObject: ["cmd": "loopback-credit", "stream": UInt64(9), "bytes": bytes],
                options: [.sortedKeys]
            )
            #expect(LoopbackForwardLine.credit(stream: 9, bytes: bytes) == expected)
            let decoded = LoopbackForwardEvent.decode(name: "loopback-credit", line: expected)
            #expect(decoded == (bytes > 0 ? .credit(stream: 9, bytes: bytes) : nil))
        }
        #expect(LoopbackForwardLine.shutdown(stream: 12) == (try JSONSerialization.data(withJSONObject: ["cmd": "loopback-shutdown", "stream": UInt64(12)], options: [.sortedKeys])))
        #expect(LoopbackForwardLine.close(stream: 12) == (try JSONSerialization.data(withJSONObject: ["cmd": "loopback-close", "stream": UInt64(12)], options: [.sortedKeys])))
        #expect(LoopbackForwardEvent.decode(name: "loopback-eof", line: Data(#"{"stream":12}"#.utf8)) == .eof(stream: 12))
        #expect(LoopbackForwardEvent.decode(name: "loopback-closed", line: Data(#"{"stream":12,"error":"reset\npeer"}"#.utf8)) == .closed(stream: 12, error: "reset\npeer"))
    }

    @Test func requestLineScannersAndUTF8FormattersMatchFoundation() {
        let standIn = ProvisionalPane.firstHandle
        #expect(!DaemonRequestExecutor.mayNameStandIn(Data(#"{"pane":\#(standIn - 1)}"#.utf8)))
        #expect(DaemonRequestExecutor.mayNameStandIn(Data(#"{"pane":\#(standIn)}"#.utf8)))
        #expect(DaemonRequestExecutor.standInReference(inLine: Data(#"{"cmd":"split","pane":\#(standIn)}"#.utf8)) == "pane=\(standIn)")
        #expect(DaemonRequestExecutor.standInReference(inLine: Data(#"{"cmd":"send","text":"\#(standIn)"}"#.utf8)) == nil)
        #expect(DaemonRequestExecutor.standInReference(inLine: Data(#"{"surface":\#(standIn + 2),"anchor":\#(standIn + 1)}"#.utf8)) == "anchor=\(standIn + 1)")

        let ws = "ws_0123456789abcdef0123456789abcdef"
        let legacy = Data(#"{"id":1,"cmd":"split","browser":5,"surface":12,"tab":9,"pane":7,"workspace":"\#(ws)","bad":"nope"}"#.utf8)
        #expect(SlowRequestLog.ids(in: legacy).map { "\($0.key)=\($0.value)" } == ["workspace=\"\(ws)\"", "pane=7", "tab=9", "surface=12", "browser=5"])
        let v2 = Data(#"{"protocol":"cmux.protocol/2","params":{"browser":3,"pane":3,"workspace":"\#(ws)"},"pane":99}"#.utf8)
        #expect(SlowRequestLog.ids(in: v2).map { "\($0.key)=\($0.value)" } == ["workspace=\"\(ws)\"", "pane=3", "browser=3"])

        for ms: UInt64 in [0, 999, 1_794_324_001_123, 2_534_023_007_999] {
            var seconds = time_t(clamping: ms / 1000)
            var parts = tm()
            gmtime_r(&seconds, &parts)
            let expected = String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                                  parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday,
                                  parts.tm_hour, parts.tm_min, parts.tm_sec, Int32(ms % 1000))
            #expect(SlowRequestLog.timestamp(milliseconds: ms) == expected)
        }

        let uuid = UUID()
        #expect(DaemonUTF8Formatters.uuidLowercase(uuid) == uuid.uuidString.lowercased())
        #expect(DaemonUTF8Formatters.uuidCompactHex(uuid) == uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))
        #expect(DaemonUTF8Formatters.uuidCompactHex(uuid, prefix: "prof_") == "prof_" + uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))

        for shell in ["zsh", "-zsh", "bash", "-bash", "fish", "sh", "nu", "dash", "ksh", "tcsh", "pwsh", "login", "~", "-~", "", "-", "vim", "zsh2", "ZSH"] {
            let expected = ["zsh", "bash", "fish", "sh", "nu", "dash", "ksh", "tcsh", "pwsh", "login", "~"]
                .contains(shell.hasPrefix("-") ? String(shell.dropFirst()) : shell)
            #expect(TerminalTitle.isBareShell(shell) == expected, "isBareShell mismatch for \(shell)")
        }

        for sample in ["", "\n", "\n\n", "a\nb", "a\nb\n", "hello 日本語\n🚀\nend"] {
            #expect(DaemonUTF8Formatters.splitNewlines(sample) == sample.components(separatedBy: "\n"))
        }
    }

    @Test func lineSplitterContiguousAndChunkedParityWithBinaryFrames() {
        var frame = Data([CmuxNextDaemon.LineSplitter.frameMagic, 1, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        frame.append(contentsOf: [0x0A, 0x41, 0x0A]) // payload contains newlines
        var wire = Data("{\"a\":1}\n".utf8)
        wire.append(frame)
        wire.append(contentsOf: "{\"b\":2}\n{\"c\":3}\n".utf8)

        var oneShot = CmuxNextDaemon.LineSplitter()
        var oneLines: [Data] = []; var oneFrames: [Data] = []
        oneShot.append(wire, line: { oneLines.append($0) }, frame: { oneFrames.append($0) })

        var chunked = CmuxNextDaemon.LineSplitter()
        var chunkLines: [Data] = []; var chunkFrames: [Data] = []
        for idx in stride(from: 0, to: wire.count, by: 5) {
            let end = min(idx + 5, wire.count)
            chunked.append(wire[idx..<end], line: { chunkLines.append($0) }, frame: { chunkFrames.append($0) })
        }
        #expect(oneLines == chunkLines)
        #expect(oneFrames == chunkFrames)
        #expect(oneLines.count == 3)
        #expect(oneFrames == [frame])
        #expect(oneShot.pending.isEmpty && chunked.pending.isEmpty)
    }

    @Test func sessionStreamItemSinglePassDecodesMixedChangesAndSidebarBatch() throws {
        let line = Data(#"""
        {"type":"stream_item","item":{"kind":"delta","idempotency_key":"k1","changes":[
            {"kind":"upsert","resource":"workspace","id":"ws_1","value":{"id":"ws_1","extra":{"ephemeral":true,"description":"d"}}},
            {"kind":"upsert","resource":"sidebar_item","id":"si_1","value":{"title":"A"}},
            {"kind":"upsert","resource":"sidebar_doc","id":"sd_1","value":{"revision":5}},
            {"kind":"state_delete","resource":"closed","id":"c_1"}
        ]}}
        """#.utf8)
        let decoded = try #require(SessionStreamItem.decode(line))
        guard case .delta(let changes) = decoded else {
            Issue.record("expected .delta"); return
        }
        #expect(changes.count == 3) // workspace, closedRemoved, sidebarBatch
        if case .sidebarBatch(let batch) = changes.last {
            #expect(batch.idempotencyKey == "k1")
            #expect(batch.changes.count == 2)
        } else {
            Issue.record("expected trailing .sidebarBatch")
        }
    }
}

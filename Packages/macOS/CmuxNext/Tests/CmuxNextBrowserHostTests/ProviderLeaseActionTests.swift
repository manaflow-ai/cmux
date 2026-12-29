@testable import CmuxNextBrowserHost
import Foundation
import Testing

/// Take over / Hand back (wow-20 idea 18, "Watch and take the wheel"): the app's
/// `lease.user` frame is the one provider.rs `Frame::LeaseUser` reads, and the
/// badge offers only the actions the host's lease state machine accepts.
@Suite struct ProviderLeaseActionTests {
    @Test func leaseUserFrameMatchesTheHostWire() throws {
        let frame = ProviderFrame.leaseUser(op: ProviderLeaseAction.takeOver.rawValue, targetID: "W", actor: nil)
        let object = ProviderCodec.jsonObject(frame)
        #expect(object["t"] as? String == "lease.user")
        #expect(object["op"] as? String == "take_over")
        #expect(object["targetId"] as? String == "W")
        #expect(object["actor"] == nil)
        let body = try JSONSerialization.data(withJSONObject: object)
        #expect(try ProviderCodec.decode(body) == frame)
    }

    @Test func offeredActionsFollowTheLeaseContract() {
        #expect(ProviderLeaseAction.offered(forWireState: "driving") == [.takeOver, .stop])
        #expect(ProviderLeaseAction.offered(forWireState: nil) == [.takeOver, .stop])
        #expect(ProviderLeaseAction.offered(forWireState: "paused") == [.takeOver, .handBack, .stop])
        #expect(ProviderLeaseAction.offered(forWireState: "user_driving") == [.handBack, .stop])
    }

    @Test func opsAreTheHostsNames() {
        #expect(ProviderLeaseAction.allCases.map(\.rawValue) == ["take_over", "hand_back", "stop"])
    }

    @Test func cdpSessionIDMatchesJSONSerializationParity() {
        let cases: [String] = [
            "{\"id\":1,\"method\":\"Page.navigate\",\"params\":{\"url\":\"https://example.com\"}}",
            "{\"id\":2,\"sessionId\":\"S-1234\",\"method\":\"Runtime.evaluate\"}",
            "  { \n \"method\": \"DOM.getDocument\", \"sessionId\" : \"sess_abc_99\" } \n ",
            "{\"id\":3,\"params\":{\"sessionId\":\"nested-must-ignore\"},\"method\":\"Target.sendMessageToTarget\"}",
            "{\"id\":4,\"sessionId\":\"first\",\"sessionId\":\"second\"}",
            "{\"id\":5,\"sessionId\":null}",
            "{\"id\":6,\"sessionId\":12345}",
            "{\"id\":7,\"sessionId\":{\"nested\":true}}",
            "{\"id\":8,\"sessionId\":\"escaped\\\"quote\\\\slash\\nline\"}",
            "{\"id\":9,\"sessionId\":\"\\u0041\\u0042\"}",
            "{\"id\":10,\"sessionId\":\"unicode-日本語-🚀\"}",
            "{\"id\":11,\"sessionId\":\"\"}",
            "{\"id\":12,\"ok\":true,\"off\":false,\"n\":-12.5e+2,\"sessionId\":\"after-primitives\"}",
            "{\"id\":13,\"sessionId\":\"unclosed\"",
            "{\"id\":14,\"sessionId\":\"trailing\"} garbage",
            "{\"id\":15,\"sessionId\":\"badnum\",\"x\":1e}",
            "",
            "[1,2,3]",
            "not json at all",
        ]
        for msg in cases {
            #expect(CDPRawIDMap.sessionID(of: msg) == CDPRawIDMap.sessionIDSlowPath(of: msg), "mismatch for: \(msg)")
        }
    }

    @Test func cdpErrorReplyMatchesJSONSerializationByteForByte() throws {
        let cases: [(Int, String?, String)] = [
            (1, nil, "tab closed"),
            (0, "", "plain"),
            (-42, "S/1\"2\\3", "slash/quote\"back\\ctrl\u{08}\u{0C}\n\r\t\u{00}\u{1F}日本語🚀"),
            (Int.max, "sess-99", "relay failed: https://example.com/a/b"),
            (Int.min, nil, "min"),
        ]
        for (hostID, sessionID, text) in cases {
            var ref: [String: Any] = ["id": hostID, "error": ["code": -32000, "message": text]]
            if let sessionID { ref["sessionId"] = sessionID }
            let expected = String(decoding: try JSONSerialization.data(withJSONObject: ref, options: [.sortedKeys]), as: UTF8.self)
            #expect(CDPRawIDMap.errorReply(hostID: hostID, sessionID: sessionID, text: text) == expected)
        }
    }

    @Test func providerCodecEncodeDecodeAndStreamParity() throws {
        let lease = ProviderLease(session: "s1", actor: "agent", onBehalfOf: "user", origin: "mcp",
                                  label: "Work \"1\" / \n", sinceMs: 1_700_000_000_000, state: "driving", terminal: "t1")
        let frames: [ProviderFrame] = [
            .cdp(targetID: "tab-1", message: "{\"id\":1,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"\\\"hi\\n/\\\"\"}}"),
            .cdp(targetID: "tab-unicode-日本語", message: "ctrl:\u{00}\u{08}\u{0C}\u{1F}🚀"),
            .cdpAttach(targetID: "t-attach"),
            .cdpDetach(targetID: "t-detach"),
            .userInput(targetID: "t-input"),
            .leaseUser(op: "take_over", targetID: "t1", actor: "me"),
            .leaseUser(op: "stop", targetID: nil, actor: nil),
            .helloAck(agentBundle: "console.log(\"ok\")", agentBundleSHA: "deadbeef"),
            .tabAccess(targetID: "t2", extensionHostAccess: true, userOverride: false, extensions: []),
            .tabAccess(targetID: "t3", extensionHostAccess: false, userOverride: true, extensions: ["ext-a", "ext/\"b\""]),
            .lease(targetID: "t4", lease: lease),
            .lease(targetID: "t5", lease: nil),
            .unknown(tag: "future.frame"),
        ]
        var decoder = ProviderFrameDecoder()
        for frame in frames {
            let encoded = try ProviderCodec.encode(frame)
            let body = encoded.dropFirst(4)
            // Verify JSON validity against JSONSerialization and exact decode round-trip
            #expect((try? JSONSerialization.jsonObject(with: Data(body))) is [String: Any])
            #expect(try ProviderCodec.decode(Data(body)) == frame)
            // Stream chunk-by-chunk through ProviderFrameDecoder
            let bytes = Array(encoded)
            decoder.push(Data(bytes.prefix(3)))
            #expect(try decoder.next() == nil)
            decoder.push(Data(bytes.dropFirst(3)))
            #expect(try decoder.next() == frame)
            #expect(try decoder.next() == nil)
        }
        // Unicode \uXXXX escape fallback, duplicate keys, and error parity
        let escaped = Data("{\"t\":\"cdp\",\"targetId\":\"\\u0041\",\"message\":\"ok\"}".utf8)
        #expect(try ProviderCodec.decode(escaped) == .cdp(targetID: "A", message: "ok"))
        let dup = Data("{\"t\":\"user.input\",\"targetId\":\"old\",\"targetId\":\"new\"}".utf8)
        let dupRefTarget = (try JSONSerialization.jsonObject(with: dup) as? [String: Any])?["targetId"] as? String
        #expect(try ProviderCodec.decode(dup) == .userInput(targetID: dupRefTarget ?? ""))
        #expect(throws: ProviderCodecError.notJSON) { _ = try ProviderCodec.decode(Data("{\"t\":\"user.input\",\"targetId\":\"a\"} junk".utf8)) }
        #expect(throws: ProviderCodecError.missing(field: "targetId", in: "cdp")) { _ = try ProviderCodec.decode(Data("{\"t\":\"cdp\",\"message\":\"x\"}".utf8)) }
        #expect(throws: ProviderCodecError.missing(field: "t", in: "frame")) { _ = try ProviderCodec.decode(Data("{}".utf8)) }
    }
}

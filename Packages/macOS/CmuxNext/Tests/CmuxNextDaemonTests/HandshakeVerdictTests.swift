import Foundation
import Testing
@testable import CmuxNextDaemon

/// The app's handshake asks Rust for its verdict (`HandshakeVerdict`, cmux-daemon-conn-core
/// `handshake`) instead of requiring one protocol number. An older or a newer daemon in the
/// window connects; one past it gets a typed refusal that says which side to update.
struct HandshakeVerdictTests {
    private static func reply(app: String = "cmux-tui", protocol: Int, minProtocol: Int? = nil,
                              capabilities: [String] = ["origin-claim-v1", "machine-identity-v1"]) -> Data {
        var data: [String: Any] = ["app": app, "protocol": `protocol`, "capabilities": capabilities,
                                   "session": "cmux-app-test", "generation": "gen-1"]
        if let minProtocol { data["min_protocol"] = minProtocol }
        return try! JSONSerialization.data(withJSONObject: ["id": 1, "ok": true, "data": data])
    }

    @Test func aNewerDaemonInTheWindowConnects() {
        #expect(HandshakeVerdict.refusal(identifyReply: Self.reply(protocol: 13), required: []) == nil)
        #expect(HandshakeVerdict.pageRelayRefusal(identifyReply: Self.reply(protocol: 13)) == nil)
        #expect(HandshakeVerdict.servesMachineMetadata(identifyReply: Self.reply(protocol: 13)))
    }

    @Test func theCurrentDaemonConnects() {
        #expect(HandshakeVerdict.refusal(identifyReply: Self.reply(protocol: 12), required: ["origin-claim-v1"]) == nil)
    }

    @Test func aDaemonBelowTheFloorNeedsADaemonUpdate() {
        #expect(HandshakeVerdict.refusal(identifyReply: Self.reply(protocol: 11), required: []) == .unsupportedProtocol(11))
        #expect(HandshakeVerdict.pageRelayRefusal(identifyReply: Self.reply(protocol: 11)) == .unsupportedProtocol(11))
        #expect(!HandshakeVerdict.servesMachineMetadata(identifyReply: Self.reply(protocol: 11)))
    }

    @Test func aDaemonPastThisAppNeedsAnAppUpdateAndIsNeverHandedOff() {
        let refusal = HandshakeVerdict.refusal(identifyReply: Self.reply(protocol: 20, minProtocol: 99), required: [])
        #expect(refusal == .appTooOld(minProtocol: 99))
        #expect(refusal?.isNewerOwnerRefusal == true)
        #expect(DaemonStartup.shared.isPermanent(.appTooOld(minProtocol: 99)))
    }

    @Test func missingCapabilitiesAndWrongAppStayTyped() {
        #expect(HandshakeVerdict.refusal(identifyReply: Self.reply(protocol: 12, capabilities: []), required: ["x-v1"])
            == .missingCapabilities(["x-v1"]))
        #expect(HandshakeVerdict.pageRelayRefusal(identifyReply: Self.reply(protocol: 12, capabilities: []))
            == .missingCapabilities(["origin-claim-v1"]))
        #expect(HandshakeVerdict.refusal(identifyReply: Self.reply(app: "other", protocol: 12), required: []) == .wrongApp("other"))
    }

    @Test func anUnreadableReplyIsMalformedNotAccepted() {
        #expect(HandshakeVerdict.refusal(identifyReply: Data("not json".utf8), required: []) != nil)
    }
}

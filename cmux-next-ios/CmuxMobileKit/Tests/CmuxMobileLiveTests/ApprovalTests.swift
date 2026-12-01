import CmuxMobileAgentChat
import CmuxMobileTransport
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileLive

/// Phone-signed approvals (verify/phone-approvals.md): the signed bytes match
/// acpmux and cmux-mobile-host byte for byte (same vectors as their Rust tests), and
/// the hub signs an Allow or an answer, never a deny.
@Suite struct ApprovalPayloadTests {
    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static let answers: JSONValue = .object([
        "Which?": .string("B"),
        "a\"b": .array([.string("x\ny"), .string("\u{1}")]),
        "codex": .object(["answers": .array([.string("é")])]),
    ])

    @Test func canonicalAnswersMatchAcpmux() {
        var text = ""
        ApprovalPayload.canonicalJSON(Self.answers, into: &text)
        #expect(text == #"{"Which?":"B","a\"b":["x\ny","\u0001"],"codex":{"answers":["é"]}}"#)
        #expect(ApprovalPayload.answersDigest(Self.answers) == "44ba30ad88bf4d244b42c361e7ba2a97441780fce0cdfd2a175df95d6e2d6fc8")
        #expect(ApprovalPayload.answersDigest(nil) == "")
    }

    /// Review m9: numbers print as acpmux (serde_json) prints what it read
    /// from this phone's JSON. Expected values come from serde_json 1.x.
    @Test func numbersMatchAcpmux() {
        let cases: [(Double, String)] = [
            (3, "3"), (1e15, "1000000000000000"), (1e16, "1e+16"), (1.5e16, "1.5e+16"),
            (1.2345678901234568e17, "1.2345678901234568e+17"), (0.5, "0.5"), (1e-7, "1e-7"), (-0.0, "-0.0"),
            (1.5e20, "1.5e+20"), (9_007_199_254_740_992, "9007199254740992"), (1e21, "1e+21"), (1e-5, "0.00001"),
            (1e-6, "1e-6"), (0.0001, "0.0001"), (123.456, "123.456"), (-2.5, "-2.5"), (100.25, "100.25"),
            (0.001234, "0.001234"), (12_345_678_901_234.5, "12345678901234.5"), (2e-300, "2e-300"),
            (1.7976931348623157e308, "1.7976931348623157e+308"), (-1e16, "-1e+16"), (-7, "-7"),
        ]
        for (value, expected) in cases {
            #expect(ApprovalPayload.canonicalNumber(value) == expected, "\(value)")
        }
    }

    @Test func payloadMatchesAcpmux() {
        var payload = ApprovalPayload(
            instance: "0123abcd", macDevice: "9f1c2d3e-0000-4000-8000-000000000001",
            approver: "6a7b8c9d-0000-4000-8000-000000000002", session: "sess-1", permission: "perm-7",
            option: "allow_once", nonce: String(repeating: "ab", count: 32), expiresAt: 1_760_000_000)
        #expect(payload.message.starts(with: Data("acpmux-approver-decision-v1\u{0}".utf8)))
        #expect(Self.sha256(payload.message) == "3093d49d440c85bb9f357d0940a5bbd0e822c944fdfe650e9faae0b58afb6c2c")
        payload.answers = Self.answers
        #expect(Self.sha256(payload.message) == "764300d7c596ec827c3d7ffb2b8b5819816151589c5edce1feecd0937b125fe8")
    }

    /// The vector of acpmux `mac_approvers_tests::the_wire_payload_is_fixed`.
    @Test func peerPayloadMatchesAcpmux() {
        let payload = PeerApprovalPayload(
            instance: "0123abcd", approver: "mac-9f1c2d3e4f5a6b7c", session: "sess-1", permission: "perm-7",
            toolCall: "toolu_01", option: "allow_once", nonce: String(repeating: "ab", count: 32), expiresAt: 1_760_000_000)
        #expect(payload.message.starts(with: Data("acpmux-mac-approver-decision-v1\u{0}".utf8)))
        #expect(Self.sha256(payload.message) == "e78a2bf7ed824fa614115c1c2fdc73b913c3486d1213b74e73b57c6bafcec4a0")
        // acpmux `approvers::peer_phone_id`, the id the Mac enrolls this phone under on a peer.
        #expect(PeerApprovalPayload.peerID(macDevice: "mac-device-1", phone: "iphone-1") == "phone:db7667e21fe9:iphone-1")
    }

    @Test func linkChallengeMatchesHostd() {
        let payload = LinkAuthPayload(mac: "mac-1", phone: "phone-1", nonce: "n0", identityKey: "04aa", approvalKey: "04bb", action: "pair")
        #expect(Self.sha256(payload.message) == "9b706236232d90e6548bf7de5c624845d5209a65bb08dba15e4561b85fd26ae2")
    }
}

@Suite struct ApprovalKeyTests {
    /// The user's call (2026-11-04): an Allow or an answer signs with no Face ID.
    /// The signer is made without any prompt and its signature verifies against
    /// the approval key the phone sends the Mac.
    @Test func theApprovalKeySignsWithoutAPrompt() throws {
        let keys = PhoneKeys(userID: "u1", service: "test.approval.\(UUID())", store: MemorySecretStore(), enclave: false)
        let sign = try keys.approvalSigner()
        let message = Data("allow".utf8)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: try sign(message))
        let point = try #require(Data(hexString: try keys.publicKeys().approval))
        let approval = try P256.Signing.PublicKey(x963Representation: point)
        #expect(approval.isValidSignature(signature, for: message))
        // The identity key is a different key: an identity signature is no approval.
        let identity = try P256.Signing.ECDSASignature(rawRepresentation: try keys.signIdentity(message))
        #expect(!approval.isValidSignature(identity, for: message))
    }
}

private extension Data {
    init?(hexString: String) {
        var out = Data()
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        self = out
    }
}

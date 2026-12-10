import CmuxMobileModel
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileLive

/// Starting cmux on a Mac from the phone (PROTOCOL.md "Starting cmux from a phone", "Wake"): the phone signs
/// the documented bytes with its identity key, so the Mac's helper (which holds only the phones it paired)
/// can check them; the service only forwards the request.
@Suite struct MacWakeTests {
    static let mac = "11111111-2222-3333-4444-555555555555"
    static let phone = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

    static func bytes(_ hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return data
    }

    /// The same bytes `standby.rs` `wake_message` builds: the Mac's id as listed, the phone's lowercased.
    @Test func theSignedBytesAreTheDocumentedOnes() {
        let wake = MacWake(macID: Self.mac, phoneID: Self.phone, issuedAtMs: 1_733_300_000_123, nonce: String(repeating: "ab", count: 16))
        let expected = "cmux-mobile wake v1\n11111111-2222-3333-4444-555555555555\naaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n1733300000123\n"
            + String(repeating: "ab", count: 16)
        #expect(wake.message == Data(expected.utf8))
    }

    @Test func aFreshWakeHasA32HexNonceAndTheTimeInMilliseconds() {
        let date = Date(timeIntervalSince1970: 1_733_300_000.5)
        let first = MacWake.now(macID: Self.mac, phoneID: Self.phone, at: date)
        let second = MacWake.now(macID: Self.mac, phoneID: Self.phone, at: date)
        #expect(first.issuedAtMs == 1_733_300_000_500)
        #expect(first.nonce.count == 32)
        #expect(first.nonce.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(first.nonce != second.nonce, "each wake gets its own nonce")
    }

    /// The identity key's signature over those bytes verifies against the key the Mac paired, and the body
    /// carries it as raw `r || s` hex with the lowercased phone id.
    @Test func theBodyCarriesASignatureTheMacCanCheck() throws {
        let keys = PhoneKeys(userID: "u1", service: "test.wake.\(UUID())", store: MemorySecretStore(), enclave: false)
        let wake = MacWake.now(macID: Self.mac, phoneID: Self.phone)
        let signature = try keys.signIdentity(wake.message)
        let body = wake.body(signature: signature)
        #expect(body["phoneDeviceId"] as? String == Self.phone.lowercased())
        #expect(body["issuedAtMs"] as? Int64 == wake.issuedAtMs)
        #expect(body["nonce"] as? String == wake.nonce)
        let hex = try #require(body["signature"] as? String)
        #expect(hex.count == 128)
        let key = try P256.Signing.PublicKey(x963Representation: Self.bytes(try keys.publicKeys().identity))
        let raw = Self.bytes(hex)
        #expect(key.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: raw), for: wake.message))
    }

    /// The Mac's answer: starting, running and sent keep "Starting" until the Mac comes online; a refusal ends it.
    @Test func theRepliesMapToWhatThePhoneShows() throws {
        for result in ["starting", "running", "sent"] {
            #expect(MacWake.Reply(result: result).failure == nil)
        }
        #expect(MacWake.Reply(result: "refused", reason: "stale").failure == .refused("stale"))
        let decoded = try JSONDecoder().decode(MacWake.Reply.self, from: Data(#"{"result":"refused","reason":"not_paired"}"#.utf8))
        #expect(decoded.failure == .refused("not_paired"))
        #expect(MacWake.failure(LiveAPI.Failure(status: 409, code: "standby.unavailable", message: "")) == .unavailable)
        #expect(MacWake.failure(LiveAPI.Failure(status: 404, code: "not_found", message: "")) == .refused("not_found"))
        // Too many starts is a refusal (no automatic retry hammers the limit), not a request that did not get through.
        #expect(MacWake.failure(LiveAPI.Failure(status: 429, code: "rate_limited", message: "")) == .refused("rate_limited"))
        #expect(MacWake.failure(URLError(.notConnectedToInternet)) == .unreachable)
    }

    /// The Mac lists and presence carry `standby: true` while the Mac's helper is connected; an older service omits it.
    @Test func aMacListNamesItsStandby() throws {
        let listed = try JSONDecoder().decode(LiveAPI.Mac.self, from: Data(#"{"deviceId":"m","name":"Studio","online":false,"standby":true}"#.utf8))
        #expect(listed.standby == true)
        let older = try JSONDecoder().decode(LiveAPI.Mac.self, from: Data(#"{"deviceId":"m","name":"Studio","online":false}"#.utf8))
        #expect(older.standby == nil)
    }
}

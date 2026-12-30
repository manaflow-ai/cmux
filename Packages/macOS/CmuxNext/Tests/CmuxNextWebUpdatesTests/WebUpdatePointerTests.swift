@testable import CmuxNextWebUpdates
import CryptoKit
import Foundation
@testable import CmuxNextUpdater
import Testing

/// The signed web update pointer (plans/cmux-next/web-ota.md): the app reads a pointer only under
/// a signature by a trusted key, so CI's script and the app must agree on the envelope, and any
/// changed byte, other key or other channel is refused.
struct WebUpdatePointerTests {
    /// The test key: seed 1...32 (never a real signing key).
    static let seed = Data(base64Encoded: "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=")!
    static let keysJSON = Data(#"{"keys":[{"id":"65b60673d6ed884b","ed25519":"ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ="}]}"#.utf8)
    static var keys: WebUpdateKeys { WebUpdateKeys(json: keysJSON) }

    /// Made by `scripts/cmux-next/web-ota-pointer.py payload` and `sign` with the test key.
    static let scriptEnvelope = Data(#"{"payload":"eyJhYmkiOjIsImFyY2hpdmUiOiJ3ZWItYnVuZGxlcy1iYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiLnRhci5neiIsImNoYW5uZWwiOiJldmVyeS1tZXJnZSIsImNvbW1pdCI6IjExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTEiLCJjb21taXR0ZWRfYXQiOjE3NjAwMDAwMDAsImtleSI6ImFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWEiLCJvdXRwdXRzIjoiY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjYyIsInB1Ymxpc2hlZF9hdCI6MTc5MjU0Nzc5NSwic2NoZW1hIjoxLCJzaGEyNTYiOiJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiIiwic2l6ZSI6NDJ9","schema":1,"signatures":[{"key_id":"65b60673d6ed884b","sig":"jB6xydEsPVK4aDmrhJ2wg1/RhPOkqssFRplq8SAadaNn/M74pfXYfJtXAuNAl9rACdT70R8nKNALovwUajX0CA=="}]}"#.utf8)

    /// An envelope around `payload`, signed with the test key (or `key`).
    static func envelope(_ payload: [String: Any], key: Curve25519.Signing.PrivateKey? = nil, keyID: String = "65b60673d6ed884b") throws -> Data {
        let signer = try key ?? Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let signature = try signer.signature(for: bytes)
        let envelope: [String: Any] = ["schema": 1, "payload": bytes.base64EncodedString(),
                                       "signatures": [["key_id": keyID, "sig": signature.base64EncodedString()]]]
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    static func payload(key: String = String(repeating: "a", count: 64), abi: Int = 2, committedAt: Int = 1_760_000_000,
                        channel: String = "every-merge", sha: String = String(repeating: "b", count: 64),
                        outputs: String = String(repeating: "c", count: 64), size: Int = 42) -> [String: Any] {
        ["schema": 1, "channel": channel, "key": key, "archive": "web-bundles-\(sha).tar.gz", "sha256": sha, "size": size,
         "outputs": outputs, "abi": abi, "commit": String(repeating: "1", count: 40), "committed_at": committedAt,
         "published_at": committedAt + 60]
    }

    @Test func thePointerTheScriptSignsVerifies() throws {
        let pointer = try WebUpdatePointer.verified(Self.scriptEnvelope, keys: Self.keys, channel: "every-merge")
        #expect(pointer.abi == 2)
        #expect(pointer.committedAt == 1_760_000_000)
        #expect(pointer.size == 42)
        #expect(pointer.archiveURL(base: URL(string: "https://files.cmux.com/cmux-next-web/")!).absoluteString
            == "https://files.cmux.com/cmux-next-web/\(String(repeating: "a", count: 64))/web-bundles-\(String(repeating: "b", count: 64)).tar.gz")
    }

    @Test func aChangedPayloadByteIsRefused() throws {
        var envelope = try #require(JSONSerialization.jsonObject(with: Self.scriptEnvelope) as? [String: Any])
        let payload = try #require(Data(base64Encoded: envelope["payload"] as? String ?? ""))
        let changed = String(decoding: payload, as: UTF8.self).replacingOccurrences(of: #""size":42"#, with: #""size":43"#)
        envelope["payload"] = Data(changed.utf8).base64EncodedString()
        let data = try JSONSerialization.data(withJSONObject: envelope)
        #expect(throws: WebUpdateRefusal.unsigned) { try WebUpdatePointer.verified(data, keys: Self.keys, channel: "every-merge") }
    }

    @Test func anotherKeyIsRefusedEvenUnderATrustedID() throws {
        let data = try Self.envelope(Self.payload(), key: Curve25519.Signing.PrivateKey())
        #expect(throws: WebUpdateRefusal.unsigned) { try WebUpdatePointer.verified(data, keys: Self.keys, channel: "every-merge") }
    }

    @Test func anotherChannelIsRefused() throws {
        #expect(throws: WebUpdateRefusal.wrongChannel("every-merge")) {
            try WebUpdatePointer.verified(Self.scriptEnvelope, keys: Self.keys, channel: "nightly")
        }
    }

    @Test func aMalformedPayloadIsRefusedAfterItsSignature() throws {
        var payload = Self.payload()
        payload["archive"] = "../../etc/passwd"
        let data = try Self.envelope(payload)
        #expect(throws: WebUpdateRefusal.malformed("archive name")) { try WebUpdatePointer.verified(data, keys: Self.keys, channel: "every-merge") }
        let huge = try Self.envelope(Self.payload(size: WebUpdatePointer.maximumSize + 1))
        #expect(throws: WebUpdateRefusal.malformed("size \(WebUpdatePointer.maximumSize + 1)")) {
            try WebUpdatePointer.verified(huge, keys: Self.keys, channel: "every-merge")
        }
    }

    @Test func aKeyEntryWhoseIDIsNotItsDigestIsDropped() {
        let wrong = Data(#"{"keys":[{"id":"0000000000000000","ed25519":"ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ="}]}"#.utf8)
        #expect(WebUpdateKeys(json: wrong).keys.isEmpty)
        #expect(Self.keys.keys.count == 1)
    }

    @Test func theBundledKeysLoad() {
        #expect(!WebUpdateKeys.bundled.keys.isEmpty)
    }

    @Test func deflatedBundledKeysLoadIdenticallyToRaw() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("web-update-keys-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let deflated = try (WebUpdateKeys.bundled.json as NSData).compressed(using: .zlib) as Data
        try deflated.write(to: dir.appendingPathComponent("web-update-keys.json.deflate"))
        let bundle = try #require(Bundle(url: dir))
        let loaded = try #require(WebUpdateKeys.loadJSON(from: bundle))
        #expect(loaded == WebUpdateKeys.bundled.json)
        #expect(WebUpdateKeys(json: loaded).keys.keys == WebUpdateKeys.bundled.keys.keys)
    }

    // MARK: cas/1 (RFD 0166)

    @Test func aPointersCasFieldIsReadAndAMalformedOneIsDropped() throws {
        var payload = Self.payload()
        let cas: [String: Any] = ["prefix": "cmux-next-web/cas/", "manifest": String(repeating: "e", count: 64),
                                  "pack": String(repeating: "f", count: 64)]
        payload["cas"] = cas
        let pointer = try WebUpdatePointer.verified(Self.envelope(payload), keys: Self.keys, channel: "every-merge")
        #expect(pointer.cas == .init(prefix: "cmux-next-web/cas/", manifest: String(repeating: "e", count: 64),
                                     pack: String(repeating: "f", count: 64)))
        #expect(pointer.casBase(base: URL(string: "https://files.cmux.com/cmux-next-web/")!)?.absoluteString
            == "https://files.cmux.com/cmux-next-web/cas/")
        for bad: [String: Any] in [["prefix": "../x/", "manifest": cas["manifest"]!, "pack": cas["pack"]!],
                                   ["prefix": "cmux-next-web/cas/", "manifest": "e", "pack": cas["pack"]!],
                                   ["prefix": "cmux-next-web/cas", "manifest": cas["manifest"]!, "pack": cas["pack"]!]] {
            payload["cas"] = bad
            let kept = try WebUpdatePointer.verified(Self.envelope(payload), keys: Self.keys, channel: "every-merge")
            #expect(kept.cas == nil)
        }
        payload["cas"] = "not an object"
        #expect(try WebUpdatePointer.verified(Self.envelope(payload), keys: Self.keys, channel: "every-merge").cas == nil)
        #expect(try WebUpdatePointer.verified(Self.scriptEnvelope, keys: Self.keys, channel: "every-merge").cas == nil)
    }

    /// A staged pointer (hq RFD 0224 `rollout.pct`, read in Rust with cmux-rollout's bucket): at 0
    /// no Mac takes it, and the refusal keeps the app serving what it has, quietly; at 100 every
    /// Mac does.
    @Test func aStagedPointerOutsideItsShareIsRefusedQuietly() throws {
        var payload = Self.payload()
        payload["rollout"] = ["pct": 0]
        #expect {
            try WebUpdatePointer.verified(Self.envelope(payload), keys: Self.keys, channel: "every-merge")
        } throws: { error in
            guard case .staged? = error as? WebUpdateRefusal else { return false }
            return true
        }
        #expect(WebUpdater.keepsServing(.staged("staged rollout at 0%")))
        #expect(!WebUpdater.keepsServing(.unsigned))
        payload["rollout"] = ["pct": 100]
        #expect(try WebUpdatePointer.verified(Self.envelope(payload), keys: Self.keys, channel: "every-merge").commit
            == String(repeating: "1", count: 40))
    }

    /// The test key's file with an ML-DSA-87 partner: OpenSSL's key from the envelope crate's
    /// known-answer fixture (cmux-tui/crates/cmux-signed-envelope/tests/fixtures), never a real one.
    static func hybridKeys(required: Bool) throws -> WebUpdateKeys {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../..").standardized
        let fixture = root.appending(path: "cmux-tui/crates/cmux-signed-envelope/tests/fixtures/openssl_ml_dsa_87.json")
        let pq = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        let key = try #require(pq["public_key"] as? String)
        let file: [String: Any] = ["keys": [["id": "65b60673d6ed884b", "ed25519": "ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ=",
                                             "ml_dsa_87": ["id": "362ec13714837e6c", "key": key, "required": required]]]]
        return WebUpdateKeys(json: try JSONSerialization.data(withJSONObject: file))
    }

    // The two below need the op in the linked library: the package tests link the pinned cmux-app-ffi release,
    // which has it once the release after this change is pinned (the Rust rule itself: cmux-signed-envelope's tests).
    @Test(.enabled(if: WebUpdateKeys.libraryChecksPartners))
    func aPointerWithoutItsRequiredMLDSASignatureIsRefused() throws {
        let keys = try Self.hybridKeys(required: true)
        #expect(throws: WebUpdateRefusal.unsigned) { try WebUpdatePointer.verified(Self.scriptEnvelope, keys: keys, channel: "every-merge") }
    }

    @Test(.enabled(if: WebUpdateKeys.libraryChecksPartners))
    func aPartnerNotYetRequiredStillTakesTheClassicalPointer() throws {
        let keys = try Self.hybridKeys(required: false)
        let pointer = try WebUpdatePointer.verified(Self.scriptEnvelope, keys: keys, channel: "every-merge")
        #expect(pointer.abi == 2)
    }

    @Test func aLibraryThatCannotCheckThePartnerRefusesAPointerWhoseKeyNamesOne() throws {
        var keys = try Self.hybridKeys(required: false)
        keys.checksPartners = false
        #expect(keys.namesPartner)
        #expect(throws: WebUpdateRefusal.unsigned) { try WebUpdatePointer.verified(Self.scriptEnvelope, keys: keys, channel: "every-merge") }
    }

    @Test func aLibraryThatCannotCheckPartnersStillReadsAClassicalKeysFile() throws {
        var keys = Self.keys
        keys.checksPartners = false
        #expect(!keys.namesPartner)
        #expect(try WebUpdatePointer.verified(Self.scriptEnvelope, keys: keys, channel: "every-merge").abi == 2)
    }

    @Test func anOversizedEnvelopeIsRefused() throws {
        let padding = String(repeating: " ", count: 300 * 1024)
        let huge = Data((padding + String(decoding: Self.scriptEnvelope, as: UTF8.self)).utf8)
        #expect(throws: WebUpdateRefusal.malformed("pointer envelope too large")) {
            try WebUpdatePointer.verified(huge, keys: Self.keys, channel: "every-merge")
        }
    }

    @Test func anEd25519SignatureWithAnAlgFieldIsRefused() throws {
        var envelope = try #require(JSONSerialization.jsonObject(with: Self.scriptEnvelope) as? [String: Any])
        var sigs = try #require(envelope["signatures"] as? [[String: Any]])
        sigs[0]["alg"] = "ed25519-extra"
        envelope["signatures"] = sigs
        let data = try JSONSerialization.data(withJSONObject: envelope)
        #expect(throws: WebUpdateRefusal.unsigned) {
            try WebUpdatePointer.verified(data, keys: Self.keys, channel: "every-merge")
        }
    }

    @Test func duplicateSignatureKeyIDsAreRefused() throws {
        var envelope = try #require(JSONSerialization.jsonObject(with: Self.scriptEnvelope) as? [String: Any])
        let sigs = try #require(envelope["signatures"] as? [[String: Any]])
        envelope["signatures"] = [sigs[0], sigs[0]]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        #expect {
            try WebUpdatePointer.verified(data, keys: Self.keys, channel: "every-merge")
        } throws: { _ in true }
    }

    @Test func aMalformedPartnerInKeysJSONFailsClosedWhenLibraryLacksOp() throws {
        let badJSON = Data(#"{"keys":[{"id":"65b60673d6ed884b","ed25519":"ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ=","ml_dsa_87":{"id":"0000000000000000","key":"AAAA","required":false}}]}"#.utf8)
        var keys = WebUpdateKeys(json: badJSON)
        #expect(keys.namesPartner)
        keys.checksPartners = false
        #expect(throws: WebUpdateRefusal.unsigned) {
            try WebUpdatePointer.verified(Self.scriptEnvelope, keys: keys, channel: "every-merge")
        }
    }

    @Test(.enabled(if: WebUpdateKeys.libraryChecksPartners))
    func aMalformedPartnerInKeysJSONFailsClosedWhenLibraryChecksPartners() throws {
        let badJSON = Data(#"{"keys":[{"id":"65b60673d6ed884b","ed25519":"ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ=","ml_dsa_87":{"id":"0000000000000000","key":"AAAA","required":false}}]}"#.utf8)
        var keys = WebUpdateKeys(json: badJSON)
        #expect(keys.namesPartner)
        keys.checksPartners = true
        #expect(throws: WebUpdateRefusal.unsigned) {
            try WebUpdatePointer.verified(Self.scriptEnvelope, keys: keys, channel: "every-merge")
        }
    }
}

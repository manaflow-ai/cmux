@testable import CmuxNextUpdater
import CryptoKit
import Foundation
import Testing

/// Verifies FIPS 204 ML-DSA-87 signature verification (against an independent OpenSSL 4.1.0 KAT),
/// hybrid Ed25519 + ML-DSA-87 archive envelopes, one-way local PQ ratcheting, and CUP-style
/// signed freshness ceilings for macOS Sparkle updates (CMUX-2531).
@Suite struct ArchiveSignaturePQTests {
    // Independent OpenSSL 4.1.0 FIPS 204 ML-DSA-87 KAT (same vector as HQ worker-release mldsa87):
    //   openssl genpkey -algorithm ML-DSA-87
    //   openssl pkeyutl -sign -in <(printf 'cmux-worker-release-kat')
    private static let opensslKATMsg = Data("cmux-worker-release-kat".utf8)
    private static let opensslKATPub = Data(base64Encoded:
        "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"
    )!
    private static let opensslKATSig = Data(base64Encoded:
        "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"
    )!

    @Test func verifiesIndependentOpenSSL41FIPS204KATAndRejectsTampering() {
        #expect(MLDSA87Verifier.verify(publicKey: Self.opensslKATPub, message: Self.opensslKATMsg, signature: Self.opensslKATSig))

        var badMsg = Self.opensslKATMsg
        badMsg.append(0x78)
        #expect(!MLDSA87Verifier.verify(publicKey: Self.opensslKATPub, message: badMsg, signature: Self.opensslKATSig))

        var badSig = Self.opensslKATSig
        badSig[0] ^= 0x01
        #expect(!MLDSA87Verifier.verify(publicKey: Self.opensslKATPub, message: Self.opensslKATMsg, signature: badSig))

        var badPub = Self.opensslKATPub
        badPub[badPub.count - 1] ^= 0x01
        #expect(!MLDSA87Verifier.verify(publicKey: badPub, message: Self.opensslKATMsg, signature: Self.opensslKATSig))

        #expect(!MLDSA87Verifier.verify(publicKey: Data([1, 2, 3]), message: Self.opensslKATMsg, signature: Self.opensslKATSig))
        #expect(!MLDSA87Verifier.verify(publicKey: Self.opensslKATPub, message: Self.opensslKATMsg, signature: Data([1, 2, 3])))
    }

    @Test func freshnessCeilingAndOneWayRatchetEnforcePostQuantumSecurity() throws {
        let suite = "com.cmuxterm.test.sparkle-pq.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ratchet = ArchiveSignaturePQRatchet(suiteName: suite)

        let edKey = Curve25519.Signing.PrivateKey()
        let edPub = edKey.publicKey.rawRepresentation.base64EncodedString()
        let payload = Data("cmux-sparkle-dmg-bytes".utf8)
        let edSig = try edKey.signature(for: payload).base64EncodedString()

        let tmp = FileManager.default.temporaryDirectory.appending(path: "cmux-pq-\(UUID().uuidString).dmg")
        try payload.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let now = Date(timeIntervalSince1970: 1_796_500_000)
        let policy = ArchiveSignaturePQPolicy(
            publicKeys: ["pq-2026": Self.opensslKATPub],
            requirePQ: false,
            maxSignatureAge: 3600,
            maxFutureSkew: 300
        )

        // Classical-only succeeds while ratchet is unarmed and timestamp is fresh.
        let classicalFresh = ArchiveSignature(edSignature: edSig, length: payload.count, signedAt: 1_796_499_000)
        #expect(classicalFresh.failure(checking: tmp, publicKey: edPub, pqPolicy: policy, pqRatchet: ratchet, now: now) == nil)
        #expect(!ratchet.isArmed)

        // Stale signedAt past freshness ceiling is refused.
        let stale = ArchiveSignature(edSignature: edSig, length: payload.count, signedAt: 1_796_490_000)
        #expect(stale.failure(checking: tmp, publicKey: edPub, pqPolicy: policy, pqRatchet: ratchet, now: now)?.contains("freshness ceiling") == true)

        // Future signedAt beyond skew tolerance is refused.
        let future = ArchiveSignature(edSignature: edSig, length: payload.count, signedAt: 1_796_501_000)
        #expect(future.failure(checking: tmp, publicKey: edPub, pqPolicy: policy, pqRatchet: ratchet, now: now)?.contains("future") == true)

        // Unknown PQ key ID and bad PQ signature both fail closed without arming ratchet.
        let badPQ = ArchiveSignature(
            edSignature: edSig, length: payload.count, name: tmp.lastPathComponent,
            sha256: ArchiveSignaturePQ.sha256Hex(payload), signedAt: 1_796_499_500,
            pqAlgorithm: "ML-DSA-87", pqKeyId: "pq-2026", pqSignature: Self.opensslKATSig.base64EncodedString()
        )
        #expect(badPQ.failure(checking: tmp, publicKey: edPub, pqPolicy: policy, pqRatchet: ratchet, now: now)?.contains("ML-DSA-87") == true)
        #expect(!ratchet.isArmed)

        // Once the ratchet is armed, classical-only downgrade is strictly refused.
        ratchet.arm()
        #expect(ratchet.isArmed)
        #expect(classicalFresh.failure(checking: tmp, publicKey: edPub, pqPolicy: policy, pqRatchet: ratchet, now: now)?.contains("ratchet is armed") == true)
    }

    @Test func canonicalMessageBindsAllEnvelopeFields() {
        let m1 = ArchiveSignaturePQ.canonicalMessage(
            name: "cmux-1.dmg", length: 42, sha256Hex: "ABCDEF", signedAt: 1700000000, edSignature: "ed=="
        )
        #expect(String(data: m1, encoding: .utf8) == "cmux-sparkle-archive-v1\ncmux-1.dmg\n42\nabcdef\n1700000000\ned==")
    }
}

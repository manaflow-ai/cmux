import CmuxNextTestSupport
@testable import CmuxNextUpdater
import CmuxUpdater
import CryptoKit
import Foundation
import Testing

/// Verifies FIPS 204 ML-DSA-87 signature verification (against independent OpenSSL 4.1.0 KATs),
/// Barrett `modQ` canonical bounds, hybrid Ed25519 + ML-DSA-87 archive envelopes, automatic
/// one-way local PQ ratcheting, overflow-safe CUP-style freshness ceilings, and normal Sparkle
/// pre-download gating (CMUX-2531).
@Suite nonisolated struct ArchiveSignaturePQTests {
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

    // Independent OpenSSL 4.1.0 hybrid Ed25519 + ML-DSA-87 archive KAT for end-to-end verification.
    private static let hybridArchiveName = "cmux-next-kat-999.dmg"
    private static let hybridPayload = Data("cmux-sparkle-hybrid-pq-e2e-kat-dmg-bytes".utf8)
    private static let hybridSignedAt: Int64 = 1_796_499_500
    private static let hybridEdPub = "m4GwQVWRcNARyQlG7l4b7ND8ArMldqgDqgWhSxRbG/Q="
    private static let hybridEdSig = "NOd2PgXrTe8lAjZHV7tNKii7PhV7INNsVhWTWjaQPkhkZaV5MZMb8f6bbe5VT9sBAFxdjx5HpZG2W3D4qtdPBA=="
    private static let hybridSha256 = "1c26cde4c317bd536dec4eeef40f3c5bbef4f31f5d44da2c73e11436ac1b2d29"
    private static let hybridPQPub = Data(base64Encoded:
        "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"
    )!
    private static let hybridPQSigB64 =
        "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"
    private static let hybridCtxSig = Data(base64Encoded:
        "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"
    )!

    @Test func barrettModQAlwaysReturnsCanonicalRange() {
        let q: Int64 = 8_380_417
        let samples: [Int64] = [
            0, 1, -1, q - 1, -(q - 1), q, -q, q + 1, -(q + 1),
            (q - 1) * (q - 1), -((q - 1) * (q - 1)),
            8_187_920 * q, 8_187_920 * q - 1, 8_187_920 * q + 1,
            Int64.max, Int64.min, Int64.min + 1,
        ]
        for a in samples {
            let got = MLDSA87Verifier.modQForTesting(a)
            #expect(got >= 0 && got < Int32(q), "modQ(\(a)) = \(got) out of [0, q)")
            if a != Int64.min {
                let expected = ((a % q) + q) % q
                #expect(Int64(got) == expected, "modQ(\(a)) = \(got), expected \(expected)")
            } else {
                // -2^63 mod q = (q - (2^63 mod q)) mod q
                let pos = UInt64(1) << 63
                let rem = pos % UInt64(q)
                let expected = rem == 0 ? 0 : UInt64(q) - rem
                #expect(UInt64(got) == expected)
            }
        }
    }

    @Test func verifiesIndependentOpenSSL41FIPS204KATContextAndRejectsMalformedInputs() {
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

        // Non-empty context KAT + 256-byte context rejection.
        let canon = ArchiveSignaturePQ.canonicalMessage(
            name: Self.hybridArchiveName,
            length: Self.hybridPayload.count,
            sha256Hex: Self.hybridSha256,
            signedAt: Self.hybridSignedAt,
            edSignature: Self.hybridEdSig
        )
        #expect(MLDSA87Verifier.verify(
            publicKey: Self.hybridPQPub,
            message: canon,
            signature: Self.hybridCtxSig,
            context: Data("cmux-ctx-v1".utf8)
        ))
        #expect(!MLDSA87Verifier.verify(
            publicKey: Self.hybridPQPub,
            message: canon,
            signature: Self.hybridCtxSig,
            context: Data()
        ))
        #expect(!MLDSA87Verifier.verify(
            publicKey: Self.hybridPQPub,
            message: canon,
            signature: Self.hybridCtxSig,
            context: Data(repeating: 0x41, count: 256)
        ))

        // Malformed hint tail (non-zero unused byte, unsorted indices, limit > 75) must reject.
        var badHintPad = Self.opensslKATSig
        badHintPad[badHintPad.count - 10] ^= 0x01
        #expect(!MLDSA87Verifier.verify(publicKey: Self.opensslKATPub, message: Self.opensslKATMsg, signature: badHintPad))

        var badHintLimit = Self.opensslKATSig
        badHintLimit[badHintLimit.count - 1] = 76
        #expect(!MLDSA87Verifier.verify(publicKey: Self.opensslKATPub, message: Self.opensslKATMsg, signature: badHintLimit))
    }

    @Test func endToEndHybridVerificationArmsRatchetAutomaticallyAndRejectsFieldTampering() throws {
        let suite = "com.cmuxterm.test.sparkle-pq-e2e.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ratchet = ArchiveSignaturePQRatchet(suiteName: suite)

        let tmpDir = FileManager.default.temporaryDirectory.appending(path: "cmux-pq-e2e-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let dmg = tmpDir.appending(path: Self.hybridArchiveName)
        try Self.hybridPayload.write(to: dmg)

        let now = Date(timeIntervalSince1970: Double(Self.hybridSignedAt + 500))
        let policy = ArchiveSignaturePQPolicy(
            publicKeys: ["pq-kat-2026": Self.hybridPQPub],
            requirePQ: false,
            maxSignatureAge: 3600,
            maxFutureSkew: 300
        )

        // Decode full PQ sidecar JSON to verify wire schema parity too.
        let json = """
        {
          "name": "\(Self.hybridArchiveName)",
          "edSignature": "\(Self.hybridEdSig)",
          "length": \(Self.hybridPayload.count),
          "sha256": "\(Self.hybridSha256)",
          "signedAt": \(Self.hybridSignedAt),
          "pqAlgorithm": "ML-DSA-87",
          "pqKeyId": "pq-kat-2026",
          "pqSignature": "\(Self.hybridPQSigB64)"
        }
        """
        let validSig = try JSONDecoder().decode(ArchiveSignature.self, from: Data(json.utf8))
        #expect(!ratchet.isArmed)

        // Valid hybrid Ed25519 + ML-DSA-87 passes and AUTOMATICALLY arms the local ratchet.
        #expect(validSig.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, pqRatchet: ratchet, now: now) == nil)
        #expect(ratchet.isArmed)

        // Once armed, classical-only downgrade is refused.
        let classicalOnly = ArchiveSignature(edSignature: Self.hybridEdSig, length: Self.hybridPayload.count, signedAt: Self.hybridSignedAt)
        #expect(classicalOnly.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, pqRatchet: ratchet, now: now)?.contains("ratchet is armed") == true)

        // Tampering any single bound field fails closed.
        var badName = validSig; badName.name = "other.dmg"
        #expect(badName.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, now: now) != nil)
        var badSha = validSig; badSha.sha256 = String(repeating: "0", count: 64)
        #expect(badSha.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, now: now) != nil)
        var badSignedAt = validSig; badSignedAt.signedAt = Self.hybridSignedAt + 1
        #expect(badSignedAt.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, now: now)?.contains("ML-DSA-87") == true)
        var badAlg = validSig; badAlg.pqAlgorithm = "ML-DSA-44"
        #expect(badAlg.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, now: now)?.contains("unsupported") == true)
        var unknownKey = validSig; unknownKey.pqKeyId = "unknown-key-id"
        #expect(unknownKey.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, now: now)?.contains("unknown post-quantum signing key id") == true)
        var partialPQ = classicalOnly; partialPQ.pqKeyId = "pq-kat-2026"
        #expect(partialPQ.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, now: now) != nil)
        var missingTimestamp = validSig; missingTimestamp.signedAt = nil
        #expect(missingTimestamp.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, now: now)?.contains("signedAt") == true)

        // Historical switch policy (withoutAgeCeiling) accepts valid PQ envelope older than 30 days.
        let farLater = Date(timeIntervalSince1970: Double(Self.hybridSignedAt + 90 * 24 * 3600))
        #expect(validSig.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy, now: farLater)?.contains("freshness ceiling") == true)
        #expect(validSig.failure(checking: dmg, publicKey: Self.hybridEdPub, pqPolicy: policy.withoutAgeCeiling, now: farLater) == nil)
    }

    @Test func rejectsExtremeSignedAtWithoutCrashingAndValidatesClassicalFields() throws {
        let edKey = Curve25519.Signing.PrivateKey()
        let edPub = edKey.publicKey.rawRepresentation.base64EncodedString()
        let payload = Data("cmux-sparkle-dmg-bytes".utf8)
        let edSig = try edKey.signature(for: payload).base64EncodedString()

        let tmp = FileManager.default.temporaryDirectory.appending(path: "cmux-pq-bounds-\(UUID().uuidString).dmg")
        try payload.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let now = Date(timeIntervalSince1970: 1_796_500_000)
        let policy = ArchiveSignaturePQPolicy(publicKeys: [:], requirePQ: false, maxSignatureAge: 3600, maxFutureSkew: 300)

        // Untrusted Int64.min, 0, -1, Int64.max must reject cleanly without trapping Int(Double).
        for badTs in [Int64.min, Int64.min + 1, -1, 0, Int64.max] {
            let sig = ArchiveSignature(edSignature: edSig, length: payload.count, signedAt: badTs)
            #expect(sig.failure(checking: tmp, publicKey: edPub, pqPolicy: policy, now: now) != nil)
        }

        // Policy.requirePQ == true without an armed ratchet emits policy-specific message.
        let strictPolicy = ArchiveSignaturePQPolicy(publicKeys: [:], requirePQ: true, maxSignatureAge: 3600, maxFutureSkew: 300)
        let classical = ArchiveSignature(edSignature: edSig, length: payload.count, signedAt: 1_796_499_500)
        #expect(classical.failure(checking: tmp, publicKey: edPub, pqPolicy: strictPolicy, now: now)?.contains("required by policy") == true)

        // Classical sidecars with mismatched explicit sha256 or name fail closed.
        let badSha = ArchiveSignature(edSignature: edSig, length: payload.count, sha256: String(repeating: "a", count: 64))
        #expect(badSha.failure(checking: tmp, publicKey: edPub, pqPolicy: policy, now: now)?.contains("SHA-256") == true)
        let badName = ArchiveSignature(edSignature: edSig, length: payload.count, name: "../escape.dmg")
        #expect(badName.failure(checking: tmp, publicKey: edPub, pqPolicy: policy, now: now) != nil)

        // Direct ArchiveSignaturePQ.failure checks archiveData.count == length and archiveName validity.
        let wrongLen = ArchiveSignature(edSignature: edSig, length: payload.count + 1)
        #expect(ArchiveSignaturePQ.failure(checking: wrongLen, archiveData: payload, archiveName: "a.dmg", policy: policy, now: now) != nil)
        #expect(ArchiveSignaturePQ.failure(checking: classical, archiveData: payload, archiveName: "dir/a.dmg", policy: policy, now: now) != nil)
    }

    @Test func sparkleMetadataGateEnforcesSidecarAgreementFreshnessAndRatchet() throws {
        let suite = "com.cmuxterm.test.sparkle-meta.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ratchet = ArchiveSignaturePQRatchet(suiteName: suite)

        let now = Date(timeIntervalSince1970: Double(Self.hybridSignedAt + 100))
        let policy = ArchiveSignaturePQPolicy(
            publicKeys: ["pq-kat-2026": Self.hybridPQPub],
            requirePQ: false,
            maxSignatureAge: 3600,
            maxFutureSkew: 300
        )
        let validSig = ArchiveSignature(
            edSignature: Self.hybridEdSig,
            length: Self.hybridPayload.count,
            name: Self.hybridArchiveName,
            sha256: Self.hybridSha256,
            signedAt: Self.hybridSignedAt,
            pqAlgorithm: "ML-DSA-87",
            pqKeyId: "pq-kat-2026",
            pqSignature: Self.hybridPQSigB64
        )
        #expect(ArchiveSignaturePQ.failure(
            checkingMetadata: validSig,
            archiveName: Self.hybridArchiveName,
            expectedLength: Self.hybridPayload.count,
            expectedEdSignature: Self.hybridEdSig,
            policy: policy,
            ratchet: ratchet,
            now: now
        ) == nil)
        #expect(ratchet.isArmed)

        // Disagreeing appcast edSignature or length fails closed.
        #expect(ArchiveSignaturePQ.failure(
            checkingMetadata: validSig,
            archiveName: Self.hybridArchiveName,
            expectedLength: Self.hybridPayload.count + 1,
            expectedEdSignature: Self.hybridEdSig,
            policy: policy,
            now: now
        )?.contains("disagrees") == true)
        #expect(ArchiveSignaturePQ.failure(
            checkingMetadata: validSig,
            archiveName: Self.hybridArchiveName,
            expectedLength: Self.hybridPayload.count,
            expectedEdSignature: "other-ed-sig",
            policy: policy,
            now: now
        )?.contains("disagrees") == true)

        // Stale forward update fails freshness ceiling.
        let expiredNow = Date(timeIntervalSince1970: Double(Self.hybridSignedAt + 7200))
        #expect(ArchiveSignaturePQ.failure(
            checkingMetadata: validSig,
            archiveName: Self.hybridArchiveName,
            expectedLength: Self.hybridPayload.count,
            expectedEdSignature: Self.hybridEdSig,
            policy: policy,
            now: expiredNow
        )?.contains("freshness ceiling") == true)
    }

    @Test func canonicalMessageBindsAllEnvelopeFields() {
        let m1 = ArchiveSignaturePQ.canonicalMessage(
            name: "cmux-1.dmg", length: 42, sha256Hex: "ABCDEF", signedAt: 1700000000, edSignature: "ed=="
        )
        #expect(String(data: m1, encoding: .utf8) == "cmux-sparkle-archive-v1\ncmux-1.dmg\n42\nabcdef\n1700000000\ned==")
    }

    @Test func archiveNameAndEdSignatureRejectCRLFAndNul() {
        // Swift treats "\r\n" as one Character grapheme cluster, so String.contains("\r")
        // and String.contains("\n") both return false for CRLF canonical-message injection.
        #expect(!ArchiveSignaturePQ.isValidArchiveName("cmux.dmg\r\n123"))
        #expect(!ArchiveSignaturePQ.isValidArchiveName("cmux.dmg\n123"))
        #expect(!ArchiveSignaturePQ.isValidArchiveName("cmux.dmg\r123"))
        #expect(!ArchiveSignaturePQ.isValidArchiveName("cmux.dmg\0extra"))
        #expect(ArchiveSignaturePQ.isValidArchiveName("cmux-nightly-1.dmg"))

        let payload = Data("ok".utf8)
        let now = Date(timeIntervalSince1970: 1_700_000_100)
        let policy = ArchiveSignaturePQPolicy(publicKeys: [:], requirePQ: false, maxSignatureAge: 3600, maxFutureSkew: 300)
        let crlfEd = ArchiveSignature(
            edSignature: "sig\r\ninjected",
            length: payload.count,
            name: "cmux.dmg",
            sha256: ArchiveSignaturePQ.sha256Hex(payload),
            signedAt: 1_700_000_000,
            pqAlgorithm: nil,
            pqKeyId: nil,
            pqSignature: nil
        )
        #expect(ArchiveSignaturePQ.failure(
            checking: crlfEd,
            archiveData: payload,
            archiveName: "cmux.dmg",
            policy: policy,
            now: now
        )?.contains("invalid characters") == true)
        #expect(ArchiveSignaturePQ.failure(
            checkingMetadata: crlfEd,
            archiveName: "cmux.dmg",
            expectedLength: payload.count,
            expectedEdSignature: nil,
            policy: policy,
            now: now
        )?.contains("invalid characters") == true)
    }
}

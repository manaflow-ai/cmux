public import CmuxUpdater
import CryptoKit
public import Foundation

/// Policy governing hybrid Ed25519 + ML-DSA-87 verification and CUP-style
/// signed freshness ceilings for macOS Sparkle archive signatures (CMUX-2531).
public nonisolated struct ArchiveSignaturePQPolicy: Sendable, Equatable {
    /// Default freshness ceiling (30 days): refuses replayed signed envelopes older than this.
    public static let defaultMaxSignatureAge: TimeInterval = 30 * 24 * 60 * 60
    /// Allowed clock skew into the future (5 minutes).
    public static let defaultMaxFutureSkew: TimeInterval = 300

    /// Trusted raw 2592-byte FIPS 204 ML-DSA-87 public keys indexed by key ID.
    public var publicKeys: [String: Data]
    /// When true, classical Ed25519-only signatures are always refused.
    public var requirePQ: Bool
    /// Maximum age of `signedAt` relative to `now` for forward updates.
    /// `nil` disables the age ceiling (used for explicit user-initiated historical build switches,
    /// where `--write-once` archive sidecars are immutable while PQ signature + future-skew checks still run).
    public var maxSignatureAge: TimeInterval?
    /// Maximum future skew of `signedAt` relative to `now`.
    public var maxFutureSkew: TimeInterval

    public init(
        publicKeys: [String: Data] = [:],
        requirePQ: Bool = false,
        maxSignatureAge: TimeInterval? = defaultMaxSignatureAge,
        maxFutureSkew: TimeInterval = defaultMaxFutureSkew
    ) {
        self.publicKeys = publicKeys
        self.requirePQ = requirePQ
        self.maxSignatureAge = maxSignatureAge
        self.maxFutureSkew = maxFutureSkew
    }

    /// Copy of this policy without the forward-update age ceiling (for explicit historical build switches).
    public var withoutAgeCeiling: ArchiveSignaturePQPolicy {
        var copy = self
        copy.maxSignatureAge = nil
        return copy
    }

    /// Reads optional compiled-in ML-DSA-87 public keys from Info.plist key
    /// `CMUXSparklePQPublicKeys` (`[keyID: base64RawPublicKey]`).
    public static func fromBundle(_ bundle: Bundle = .main) -> ArchiveSignaturePQPolicy {
        var keys: [String: Data] = [:]
        if let raw = bundle.object(forInfoDictionaryKey: "CMUXSparklePQPublicKeys") as? [String: String] {
            for (id, b64) in raw where !id.isEmpty {
                let compact = String(b64.unicodeScalars.filter {
                    $0 != " " && $0 != "\t" && $0 != "\n" && $0 != "\r"
                })
                if let decoded = Data(base64Encoded: compact), decoded.count == MLDSA87Verifier.publicKeySize {
                    keys[id] = decoded
                }
            }
        }
        let requirePQ = (bundle.object(forInfoDictionaryKey: "CMUXSparkleRequirePQ") as? Bool) ?? false
        return ArchiveSignaturePQPolicy(publicKeys: keys, requirePQ: requirePQ)
    }
}

/// One-way local ratchet for Sparkle hybrid ML-DSA-87 signatures (CMUX-2531).
///
/// Once this client observes and verifies a valid ML-DSA-87 archive signature,
/// `arm()` latches persistently in `UserDefaults`. Subsequent classical-only
/// updates (Ed25519 without valid ML-DSA-87) are refused to prevent downgrade.
public nonisolated struct ArchiveSignaturePQRatchet: Sendable {
    public static let defaultsKey = "cmux.updater.sparklePQRatchetArmed"
    public static let standard = ArchiveSignaturePQRatchet(suiteName: nil)

    private let suiteName: String?

    public init(suiteName: String?) {
        self.suiteName = suiteName
    }

    private func defaults() -> UserDefaults? {
        if let suiteName {
            return UserDefaults(suiteName: suiteName)
        }
        return .standard
    }

    public var isArmed: Bool {
        defaults()?.bool(forKey: Self.defaultsKey) ?? false
    }

    /// Latches the ratchet one-way; never disarms.
    public func arm() {
        defaults()?.set(true, forKey: Self.defaultsKey)
    }
}

/// Hybrid PQ + freshness verification for ``ArchiveSignature`` (CMUX-2531).
public nonisolated struct ArchiveSignaturePQ: Sendable {
    public init() {}

    public static let algorithmName = "ML-DSA-87"

    /// Validates an archive filename bound into canonical messages (single path component, no newlines).
    public static func isValidArchiveName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        // Inspect unicodeScalars rather than Character: Swift merges CRLF ("\r\n")
        // into a single Character grapheme cluster that equals neither "\r" nor "\n".
        return !name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\\" || $0 == "\n" || $0 == "\r" || $0 == "\0" })
    }

    /// Validates an EdDSA signature string bound into newline-delimited canonical messages.
    private static func isValidEdSignature(_ edSignature: String) -> Bool {
        !edSignature.isEmpty && !edSignature.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" })
    }

    /// Canonical domain-separated message signed by ML-DSA-87 in `<dmg>.signature.json`.
    /// Binds filename, byte length, SHA-256 digest, UTC Unix signing timestamp, and Ed25519 signature.
    public static func canonicalMessage(
        name: String,
        length: Int,
        sha256Hex: String,
        signedAt: Int64,
        edSignature: String
    ) -> Data {
        let text = "cmux-sparkle-archive-v1\n\(name)\n\(length)\n\(sha256Hex.lowercased())\n\(signedAt)\n\(edSignature)"
        return Data(text.utf8)
    }

    /// Computes lowercase 64-hex SHA-256 of `data`.
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Overflow-safe timestamp freshness validation (never converts untrusted `Int64` differences via `Int(Double)`).
    private static func timestampFailure(
        signedAt: Int64,
        policy: ArchiveSignaturePQPolicy,
        now: Date
    ) -> String? {
        guard signedAt > 0 else {
            return "the download's signature has a non-positive signedAt timestamp"
        }
        let nowSec = Int64(now.timeIntervalSince1970.rounded(.towardZero))
        let (age, overflow) = nowSec.subtractingReportingOverflow(signedAt)
        if overflow {
            return signedAt < 0
                ? "the download's signature is too old (overflows freshness ceiling)"
                : "the download's signature timestamp is in the future"
        }
        if let maxAge = policy.maxSignatureAge, maxAge.isFinite {
            let maxAgeSec = maxAge <= 0 ? Int64(0) : Int64(min(maxAge, Double(Int64.max / 2)).rounded(.towardZero))
            if age > maxAgeSec {
                return "the download's signature is too old (\(age)s > \(maxAgeSec)s freshness ceiling)"
            }
        }
        if policy.maxFutureSkew.isFinite {
            let maxSkewSec = policy.maxFutureSkew <= 0
                ? Int64(0)
                : Int64(min(policy.maxFutureSkew, Double(Int64.max / 2)).rounded(.towardZero))
            if age < -maxSkewSec {
                return "the download's signature timestamp is in the future"
            }
        }
        return nil
    }

    /// Verifies freshness (`signedAt`) and hybrid ML-DSA-87 signature after classical Ed25519
    /// has already passed on downloaded archive bytes. Arms `ratchet` only on a verified ML-DSA-87 signature.
    /// Returns nil on success, else a plain-language refusal reason.
    public static func failure(
        checking signature: ArchiveSignature,
        archiveData: Data,
        archiveName: String,
        policy: ArchiveSignaturePQPolicy,
        ratchet: ArchiveSignaturePQRatchet? = nil,
        now: Date = Date()
    ) -> String? {
        guard isValidArchiveName(archiveName) else {
            return "invalid archive name: \(archiveName)"
        }
        guard let length = signature.length, length >= 0, length == archiveData.count else {
            return "the download's length does not match the signed envelope"
        }
        guard isValidEdSignature(signature.edSignature) else {
            return "the download's EdDSA signature contains invalid characters"
        }
        let actualSha = sha256Hex(archiveData)
        if let declaredName = signature.name {
            guard isValidArchiveName(declaredName), declaredName == archiveName else {
                return "archive signature names \(declaredName), expected \(archiveName)"
            }
        }
        if let declaredSha = signature.sha256 {
            guard declaredSha.lowercased() == actualSha else {
                return "the download's SHA-256 does not match the signed envelope"
            }
        }
        return verifyEnvelope(
            signature: signature,
            archiveName: archiveName,
            length: length,
            sha256Hex: actualSha,
            policy: policy,
            ratchet: ratchet,
            now: now
        )
    }

    /// Verifies `<dmg>.signature.json` metadata before Sparkle downloads an update item (normal
    /// Sparkle automatic/manual updates). Checks agreement with the appcast enclosure, freshness
    /// ceiling (`signedAt`), hybrid ML-DSA-87 signature over the canonical envelope, and one-way
    /// PQ ratchet enforcement.
    public static func failure(
        checkingMetadata signature: ArchiveSignature,
        archiveName: String,
        expectedLength: Int?,
        expectedEdSignature: String?,
        policy: ArchiveSignaturePQPolicy,
        ratchet: ArchiveSignaturePQRatchet? = nil,
        now: Date = Date()
    ) -> String? {
        guard isValidArchiveName(archiveName) else {
            return "invalid archive name: \(archiveName)"
        }
        guard let length = signature.length, length >= 0 else {
            return "the update's signature names no valid length"
        }
        if let expectedLength, expectedLength > 0, length != expectedLength {
            return "update sidecar length \(length) disagrees with appcast length \(expectedLength)"
        }
        guard isValidEdSignature(signature.edSignature) else {
            return "the update's EdDSA signature contains invalid characters"
        }
        if let expectedEdSignature, !expectedEdSignature.isEmpty, signature.edSignature != expectedEdSignature {
            return "update sidecar EdDSA signature disagrees with appcast enclosure"
        }
        if let declaredName = signature.name {
            guard isValidArchiveName(declaredName), declaredName == archiveName else {
                return "archive signature names \(declaredName), expected \(archiveName)"
            }
        }
        let normalizedSha: String?
        if let declaredSha = signature.sha256?.lowercased() {
            guard declaredSha.count == 64, declaredSha.allSatisfy({ $0.isHexDigit }) else {
                return "the update's signed envelope has a malformed SHA-256"
            }
            normalizedSha = declaredSha
        } else {
            normalizedSha = nil
        }
        return verifyEnvelope(
            signature: signature,
            archiveName: archiveName,
            length: length,
            sha256Hex: normalizedSha,
            policy: policy,
            ratchet: ratchet,
            now: now
        )
    }

    private static func verifyEnvelope(
        signature: ArchiveSignature,
        archiveName: String,
        length: Int,
        sha256Hex: String?,
        policy: ArchiveSignaturePQPolicy,
        ratchet: ArchiveSignaturePQRatchet?,
        now: Date
    ) -> String? {
        let hasAnyPQField = signature.pqSignature != nil || signature.pqKeyId != nil || signature.pqAlgorithm != nil
        let ratchetArmed = ratchet?.isArmed == true

        if let signedAt = signature.signedAt {
            if let tsError = timestampFailure(signedAt: signedAt, policy: policy, now: now) {
                return tsError
            }
        }

        guard hasAnyPQField else {
            if ratchetArmed {
                return "classical-only update signature refused: post-quantum ML-DSA-87 ratchet is armed"
            }
            if policy.requirePQ {
                return "classical-only update signature refused: post-quantum ML-DSA-87 signature is required by policy"
            }
            return nil
        }

        guard signature.pqAlgorithm == algorithmName else {
            return "unsupported post-quantum signature algorithm: \(signature.pqAlgorithm ?? "missing")"
        }
        guard let signedAt = signature.signedAt else {
            return "post-quantum archive signature is missing signedAt timestamp"
        }
        guard let declaredName = signature.name, isValidArchiveName(declaredName), declaredName == archiveName else {
            return "post-quantum archive signature names \(signature.name ?? "missing"), expected \(archiveName)"
        }
        guard let declaredSha = signature.sha256?.lowercased(),
              declaredSha.count == 64,
              declaredSha.allSatisfy({ $0.isHexDigit }),
              (sha256Hex == nil || declaredSha == sha256Hex) else {
            return "the download's SHA-256 does not match the signed envelope"
        }
        guard let keyID = signature.pqKeyId, let pubKey = policy.publicKeys[keyID] else {
            return "unknown post-quantum signing key id: \(signature.pqKeyId ?? "missing")"
        }
        guard let sigB64 = signature.pqSignature, let sigBytes = Data(base64Encoded: sigB64) else {
            return "post-quantum signature is not valid base64"
        }
        let message = canonicalMessage(
            name: declaredName,
            length: length,
            sha256Hex: declaredSha,
            signedAt: signedAt,
            edSignature: signature.edSignature
        )
        guard MLDSA87Verifier.verify(publicKey: pubKey, message: message, signature: sigBytes) else {
            return "the download's ML-DSA-87 post-quantum signature does not check"
        }
        ratchet?.arm()
        return nil
    }

    /// Pre-download gate for normal Sparkle updates (CMUX-2531): fetches `<dmg>.signature.json`,
    /// verifies agreement with the appcast item, enforces the 30-day freshness ceiling, verifies
    /// ML-DSA-87, and enforces/arms the one-way local PQ ratchet (never arming `.standard` on a test feed).
    public static func verifyUpdateItem(
        _ item: UpdateVerificationTarget,
        isTestFeed: Bool,
        policy: ArchiveSignaturePQPolicy = ArchiveSignaturePQPolicy.fromBundle(),
        ratchet overrideRatchet: ArchiveSignaturePQRatchet? = nil,
        now: Date = Date(),
        fetch: @Sendable (URL) async -> ArchiveSignature.SidecarFetchResult = ArchiveSignature.downloadSidecar
    ) async -> String? {
        guard let url = item.fileURL else { return "update item has no download URL" }
        let ratchet: ArchiveSignaturePQRatchet? = overrideRatchet ?? (isTestFeed ? nil : .standard)
        if url.scheme != "https" {
            if policy.requirePQ || ratchet?.isArmed == true {
                return "non-HTTPS update URL refused while post-quantum verification is required"
            }
            return nil
        }
        switch await ArchiveSignature.fetchPublished(for: url, fetch: fetch) {
        case .failed(let reason):
            return reason
        case .notFound:
            if ratchet?.isArmed == true {
                return "missing signature sidecar refused: post-quantum ML-DSA-87 ratchet is armed"
            }
            if policy.requirePQ {
                return "missing signature sidecar refused: post-quantum ML-DSA-87 signature is required by policy"
            }
            return nil
        case .found(let sig):
            return failure(
                checkingMetadata: sig,
                archiveName: url.lastPathComponent,
                expectedLength: item.contentLength,
                expectedEdSignature: item.edSignature,
                policy: policy,
                ratchet: ratchet,
                now: now
            )
        }
    }
}

import CmuxEgress
import CmuxNextCompat
public import Foundation

/// The EdDSA signature Sparkle checks before it installs an update, for a build a Switch downloads
/// itself (``BuildSwitchDownload``). The feed's item carries it while the build is on the feed; once
/// the feed drops the build (it keeps two), `<dmg>.signature.json` beside the DMG carries the same
/// signature (scripts/ci/publish-nightly-next-r2.py `signature`). Either way the key is this app's
/// own `SUPublicEDKey`, so a host that serves other bytes, or a signature file that names other
/// bytes, fails the check: the signature file needs no trust of its own.
nonisolated public struct ArchiveSignature: Sendable, Equatable, Decodable {
    /// Archive filename bound by the sidecar envelope (optional on feed-only signatures).
    public var name: String?
    /// `sparkle:edSignature`: base64 Ed25519 over the archive's bytes.
    public var edSignature: String
    /// The enclosure's `length`; a signature without one is refused.
    public var length: Int?
    /// Lowercase hex SHA-256 of the archive bytes (required when ML-DSA-87 fields are present).
    public var sha256: String?
    /// UTC Unix seconds when the publisher signed the envelope (CUP-style freshness ceiling).
    public var signedAt: Int64?
    /// Post-quantum algorithm identifier (`"ML-DSA-87"`).
    public var pqAlgorithm: String?
    /// Key ID matching a trusted ML-DSA-87 public key in `ArchiveSignaturePQPolicy`.
    public var pqKeyId: String?
    /// Base64 FIPS 204 ML-DSA-87 signature over `ArchiveSignaturePQ.canonicalMessage(...)`.
    public var pqSignature: String?

    public init(
        edSignature: String,
        length: Int? = nil,
        name: String? = nil,
        sha256: String? = nil,
        signedAt: Int64? = nil,
        pqAlgorithm: String? = nil,
        pqKeyId: String? = nil,
        pqSignature: String? = nil
    ) {
        self.name = name
        self.edSignature = edSignature
        self.length = length
        self.sha256 = sha256
        self.signedAt = signedAt
        self.pqAlgorithm = pqAlgorithm
        self.pqKeyId = pqKeyId
        self.pqSignature = pqSignature
    }

    /// Result of fetching a `<dmg>.signature.json` sidecar over HTTPS.
    public enum SidecarFetchResult: Sendable, Equatable {
        case data(Data)
        case notFound
        case failed(String)
    }

    /// Result of loading and decoding a `<dmg>.signature.json` sidecar.
    public enum PublishedResult: Sendable, Equatable {
        case found(ArchiveSignature)
        case notFound
        case failed(String)
    }

    /// Where the publisher keeps `archive`'s signature: the archive path plus `.signature.json`,
    /// stripping any query or fragment from the enclosure URL.
    static func sidecar(for archive: URL) -> URL? {
        guard archive.scheme == "https",
              var components = URLComponents(url: archive, resolvingAgainstBaseURL: false),
              !components.path.isEmpty else { return nil }
        components.path += ".signature.json"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Status-aware HTTPS fetch for `<dmg>.signature.json` distinguishing 404 (not published)
    /// from transport errors, 5xx responses, and non-200 status codes so callers can fail closed.
    @concurrent public nonisolated static func downloadSidecar(_ url: URL) async -> SidecarFetchResult {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, response) = try await CmuxEgress.shared(site: "CmuxNextUpdater.ArchiveSignature").data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed("non-HTTP response while fetching signature sidecar")
            }
            if http.statusCode == 200 { return .data(data) }
            if http.statusCode == 404 { return .notFound }
            return .failed("signature sidecar fetch returned HTTP \(http.statusCode)")
        } catch {
            return .failed("signature sidecar fetch failed: \(error.localizedDescription)")
        }
    }

    /// Loads `<dmg>.signature.json` beside `archive`, failing closed on transport/HTTP/JSON errors.
    public static func fetchPublished(
        for archive: URL,
        fetch: @Sendable (URL) async -> SidecarFetchResult = ArchiveSignature.downloadSidecar
    ) async -> PublishedResult {
        guard let url = sidecar(for: archive) else {
            return .failed("archive URL is not HTTPS")
        }
        switch await fetch(url) {
        case .notFound:
            return .notFound
        case .failed(let reason):
            return .failed(reason)
        case .data(let data):
            do {
                return .found(try JSONDecoder().decode(ArchiveSignature.self, from: data))
            } catch {
                return .failed("invalid signature sidecar JSON: \(error.localizedDescription)")
            }
        }
    }

    /// Result of resolving an effective ``ArchiveSignature`` from feed and sidecar metadata.
    public nonisolated enum ResolutionResult: Sendable, Equatable {
        case success(ArchiveSignature)
        case failure(String)
    }

    /// Resolves the effective ``ArchiveSignature`` from an optional feed enclosure signature and
    /// a sidecar fetch result, failing closed on sidecar transport/decode errors or feed/sidecar
    /// disagreement (CMUX-2531).
    public static func resolve(
        feed: ArchiveSignature?,
        sidecar: PublishedResult
    ) -> ResolutionResult {
        switch sidecar {
        case .failed(let reason):
            return .failure(reason)
        case .found(let sidecarSig):
            if let feed {
                guard sidecarSig.edSignature == feed.edSignature, sidecarSig.length == feed.length else {
                    return .failure("sidecar signature disagrees with feed enclosure")
                }
            }
            return .success(sidecarSig)
        case .notFound:
            if let feed { return .success(feed) }
            return .failure("build has no published signature")
        }
    }

    /// Convenience wrapper for callers/tests that only care whether a valid sidecar decoded.
    static func published(for archive: URL,
                          fetch: @Sendable (URL) async -> Data? = PulledBuildWatch.download) async -> ArchiveSignature? {
        guard let url = sidecar(for: archive), let data = await fetch(url) else { return nil }
        return try? JSONDecoder().decode(ArchiveSignature.self, from: data)
    }

    /// Nil when `file` holds the archive this signs under `publicKey` (`SUPublicEDKey`, raw base64)
    /// and passes hybrid ML-DSA-87 + freshness policy checks, else why not.
    func failure(
        checking file: URL,
        publicKey: String?,
        archiveName: String? = nil,
        pqPolicy: ArchiveSignaturePQPolicy = ArchiveSignaturePQPolicy.fromBundle(),
        pqRatchet: ArchiveSignaturePQRatchet? = nil,
        now: Date = Date()
    ) -> String? {
        guard let publicKey, !publicKey.isEmpty, !publicKey.hasPrefix("$(") else { return "this app has no update signing key" }
        // Every signature the publisher writes names its length: one that names none (or a bad one) is refused.
        guard let length, length >= 0 else { return "the download's signature names no length" }
        guard let data = try? Data(blockingContentsOf: file, options: .alwaysMapped) else { return "could not read the download" }
        if data.count != length { return "the download is \(data.count) bytes, its feed item says \(length)" }
        guard ContentSignature.verify(data, signature: edSignature, publicKey: publicKey) else {
            return "the download's EdDSA signature does not check"
        }
        return ArchiveSignaturePQ.failure(
            checking: self,
            archiveData: data,
            archiveName: archiveName ?? file.lastPathComponent,
            policy: pqPolicy,
            ratchet: pqRatchet,
            now: now
        )
    }
}

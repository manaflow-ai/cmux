import CmuxNextCompat
import CryptoKit
public import Foundation

/// One web update channel's pointer (plans/cmux-next/web-ota.md): the web bundle archive the
/// channel serves now. CI writes it with scripts/cmux-next/web-ota-pointer.py as an envelope
/// around exact payload bytes; ``verified(_:keys:channel:)`` checks an ed25519 signature by a
/// trusted key (``WebUpdateKeys``) before it reads any payload field, then Rust reads and checks
/// the payload (`web_updates.read_pointer`, cmux-app-ffi src/updater/web_updates.rs).
nonisolated public struct WebUpdatePointer: Sendable, Equatable, Codable {
    public var channel: String
    /// The bundles' source key (web-bundle-key.py --source); also the folder an update installs in.
    public var key: String
    /// `web-bundles-<sha256>.tar.gz` under `cmux-next-web/<key>/`.
    public var archive: String
    public var sha256: String
    public var size: Int
    /// The digest of the unpacked tree (web-bundle-key.py --outputs, ``WebUpdateTree``).
    public var outputs: String
    /// The native interface the bundles need (webviews/src/web-abi.json).
    public var abi: Int
    public var commit: String
    /// When ``commit`` was made, unix seconds.
    public var committedAt: Int
    public var publishedAt: Int
    /// The same tree as `cas/1` objects (RFD 0166, cmuxterm-hq docs/rfd/0166-own-cdn.md), when CI
    /// published them: an app holding an older update moves only the chunks it lacks. Nil on older
    /// pointers, and when the field is malformed (Rust drops it; the archive still serves).
    public var cas: Cas?

    /// `cas`: a manifest and a pack under `prefix` on the archive's host (`cmux-next-web/cas/`):
    /// two 64-hex ids and a relative folder of lowercase words, checked in Rust.
    nonisolated public struct Cas: Sendable, Equatable, Codable {
        public var prefix: String
        public var manifest: String
        public var pack: String

        public init(prefix: String, manifest: String, pack: String) {
            self.prefix = prefix
            self.manifest = manifest
            self.pack = pack
        }
    }

    nonisolated enum CodingKeys: String, CodingKey {
        case channel, key, archive, sha256, size, outputs, abi, commit, cas
        case committedAt = "committed_at", publishedAt = "published_at"
    }

    public init(channel: String, key: String, archive: String, sha256: String, size: Int, outputs: String, abi: Int,
                commit: String, committedAt: Int, publishedAt: Int, cas: Cas? = nil) {
        self.channel = channel
        self.key = key
        self.archive = archive
        self.sha256 = sha256
        self.size = size
        self.outputs = outputs
        self.abi = abi
        self.commit = commit
        self.committedAt = committedAt
        self.publishedAt = publishedAt
        self.cas = cas
    }

    nonisolated public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(channel: c.decode(String.self, forKey: .channel), key: c.decode(String.self, forKey: .key),
                      archive: c.decode(String.self, forKey: .archive), sha256: c.decode(String.self, forKey: .sha256),
                      size: c.decode(Int.self, forKey: .size), outputs: c.decode(String.self, forKey: .outputs),
                      abi: c.decode(Int.self, forKey: .abi), commit: c.decode(String.self, forKey: .commit),
                      committedAt: c.decode(Int.self, forKey: .committedAt), publishedAt: c.decode(Int.self, forKey: .publishedAt))
        // A malformed `cas` never refuses the pointer: the archive is the floor.
        cas = (try? c.decodeIfPresent(Cas.self, forKey: .cas)).flatMap { $0 }
    }

    /// The largest archive the app downloads.
    public static let maximumSize = 200 << 20
    /// The largest signed pointer envelope the app accepts.
    public static let maximumEnvelopeBytes = 256 * 1024
    private static let maximumSignatures = 32

    package static func canonicalBase64Decode(_ text: String) -> Data? {
        guard let decoded = Data(base64Encoded: text), decoded.base64EncodedString() == text else { return nil }
        return decoded
    }

    /// The pointer `data` (an envelope) holds when a trusted key signed it and it is well formed
    /// for `channel`.
    public static func verified(_ data: Data, keys: WebUpdateKeys, channel: String) throws(WebUpdateRefusal) -> WebUpdatePointer {
        guard data.count <= maximumEnvelopeBytes else { throw .malformed("pointer envelope too large") }
        guard let envelope = try? JSONCoders.decode(Envelope.self, from: data), envelope.schema == 1,
              envelope.signatures.count <= maximumSignatures,
              let payload = Self.canonicalBase64Decode(envelope.payload)
        else { throw .malformed("not a pointer envelope") }
        var seenKeyIDs = Set<String>()
        for signature in envelope.signatures {
            guard seenKeyIDs.insert(signature.keyID).inserted else { throw .malformed("duplicate signature key id") }
        }
        let signed = envelope.signatures.contains { signature in
            guard signature.alg == nil,
                  let key = keys.keys[signature.keyID],
                  let bytes = Self.canonicalBase64Decode(signature.sig),
                  bytes.count == 64
            else { return false }
            return key.isValidSignature(bytes, for: payload)
        }
        guard signed else { throw .unsigned }
        guard let text = String(data: payload, encoding: .utf8) else { throw .malformed("not a pointer payload") }
        // The hybrid rule (cmux-signed-envelope hybrid.rs): the ML-DSA-87 partner's signature, when
        // the keys file names one and it is required or the ratchet has armed, must check too.
        // A library without the op (older than this Swift) cannot check a partner: with none named the
        // classical result stands (the rule adds nothing), with one named the pointer is refused.
        if keys.checksPartners {
            guard let envelopeText = String(data: data, encoding: .utf8), let keysText = String(data: keys.json, encoding: .utf8)
            else { throw .malformed("not a pointer envelope") }
            var open: [String: Any] = ["envelope": envelopeText, "keys": keysText]
            if let ratchet = keys.ratchet { open["ratchet"] = ratchet.path(percentEncoded: false) }
            let opened = UpdaterRust.call(WebUpdateKeys.openOp, open) as? [String: Any]
            guard opened?["ok"] as? Bool == true else { throw WebUpdateRefusal(rust: opened?["refusal"]) }
            // Enforce byte-for-byte agreement between Swift's JSONDecoder payload and Rust's
            // serde_json verified payload to prevent parser-differential attacks.
            guard let rustPayload = opened?["payload"] as? String, rustPayload == text else { throw .unsigned }
        } else if keys.namesPartner {
            throw .unsigned
        }
        let reply = UpdaterRust.call("web_updates.read_pointer", ["payload": text, "channel": channel]) as? [String: Any]
        guard let body = reply?["pointer"], let data = try? JSONSerialization.data(withJSONObject: body),
              let pointer = try? JSONCoders.decode(WebUpdatePointer.self, from: data)
        else { throw WebUpdateRefusal(rust: reply?["refusal"]) }
        return pointer
    }

    /// The archive's URL under `base` (`https://files.cmux.com/cmux-next-web/`).
    public func archiveURL(base: URL) -> URL {
        base.appending(path: key, directoryHint: .isDirectory).appending(path: archive, directoryHint: .notDirectory)
    }

    /// The folder of the `cas/1` objects on the archive's host (`base`'s scheme and host), nil
    /// without a `cas` field.
    public func casBase(base: URL) -> URL? {
        guard let cas, let host = base.host(), let scheme = base.scheme else { return nil }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.port = base.port
        parts.path = "/" + cas.prefix
        return parts.url
    }

    package nonisolated struct Envelope: Decodable {
        package nonisolated struct Signature: Decodable {
            package var keyID: String
            package var alg: String?
            package var sig: String
            nonisolated enum CodingKeys: String, CodingKey { case keyID = "key_id", alg, sig }
        }
        package var schema: Int
        package var payload: String
        package var signatures: [Signature]
    }

}

/// The ed25519 keys a pointer may be signed with: `CmuxNextUpdater`'s `Resources/web-update-keys.json`,
/// the same file CI's verify step reads.
nonisolated public struct WebUpdateKeys: Sendable {
    var keys: [String: Curve25519.Signing.PublicKey]
    /// The keys file itself: Rust reads its `ml_dsa_87` partners (`web_updates.open_envelope`).
    var json: Data
    /// Where the one-way ML-DSA-87 ratchet is kept across launches; nil keeps it in memory.
    var ratchet: URL?
    /// Whether a key names an ML-DSA-87 partner (`ml_dsa_87`).
    var namesPartner: Bool
    /// Whether the linked library checks the hybrid rule (``openOp``); a test sets it to stand for an older library.
    var checksPartners = Self.libraryChecksPartners

    package static let openOp = "web_updates.open_envelope"
    package static let libraryChecksPartners = UpdaterRust.knows(openOp)

    /// The keys in `data`; an entry whose id is not the first 16 hex digits of its key's SHA-256
    /// is dropped.
    public init(json data: Data, ratchet: URL? = nil) {
        self.json = data
        self.ratchet = ratchet
        let entries = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["keys"] as? [[String: Any]]
        self.namesPartner = entries?.contains { entry in entry["ml_dsa_87"].map { !($0 is NSNull) } ?? false } ?? false
        nonisolated struct File: Decodable {
            nonisolated struct Key: Decodable { var id: String; var ed25519: String }
            var keys: [Key]
        }
        var keys: [String: Curve25519.Signing.PublicKey] = [:]
        for entry in (try? JSONCoders.decode(File.self, from: data))?.keys ?? [] {
            guard let raw = WebUpdatePointer.canonicalBase64Decode(entry.ed25519), raw.count == 32,
                  Self.id(of: raw) == entry.id,
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
            else { continue }
            keys[entry.id] = key
        }
        self.keys = keys
    }

    package static func id(of raw: Data) -> String {
        HexEncoding.lowercase(SHA256.hash(data: raw).prefix(8))
    }

    /// Reads `web-update-keys.json` raw or raw-deflated (`web-update-keys.json.deflate`, packed by
    /// `scripts/cmux-next/pack-webviews-chunks.py`) from a resource bundle.
    package static func loadJSON(from bundle: Bundle) -> Data? {
        if let url = bundle.url(forResource: "web-update-keys", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            return data
        }
        guard let url = bundle.url(forResource: "web-update-keys.json", withExtension: "deflate"),
              let stored = try? Data(contentsOf: url) else {
            return nil
        }
        return try? (stored as NSData).decompressed(using: .zlib) as Data
    }

    /// Locates `web-update-keys.json` (or `.deflate`) inside `CmuxNext_CmuxNextUpdater.{bundle,resources}`
    /// across `.app` resources and SwiftPM test bundles on macOS and Linux.
    private static func bundledJSON(inApp: Bool) -> Data {
        let bundleNames = inApp
            ? ["CmuxNext_CmuxNextUpdater.bundle"]
            : ["CmuxNext_CmuxNextUpdater.bundle", "CmuxNext_CmuxNextUpdater.resources"]
        var roots: [URL] = [Bundle.main.resourceURL, Bundle.main.bundleURL].compactMap { $0 }
        if !inApp {
            roots.append(Bundle.main.bundleURL.deletingLastPathComponent())
            for bundle in Bundle.allBundles {
                if bundleNames.contains(bundle.bundleURL.lastPathComponent),
                   let data = loadJSON(from: bundle) {
                    return data
                }
                if let resourceURL = bundle.resourceURL { roots.append(resourceURL) }
                roots.append(bundle.bundleURL)
                roots.append(bundle.bundleURL.deletingLastPathComponent())
            }
        }
        var seen: Set<URL> = []
        for root in roots where seen.insert(root).inserted {
            for name in bundleNames {
                if let bundle = Bundle(url: root.appendingPathComponent(name)),
                   let data = loadJSON(from: bundle) {
                    return data
                }
            }
        }
        return Data()
    }

    /// The keys this build trusts.
    public static let bundled: WebUpdateKeys = {
        // Beside the web update store, in this build's own Application Support (BuildStatePaths): a dev
        // build's ratchet never touches nightly's. Only inside an app bundle: a test host keeps it in memory.
        let inApp = Bundle.main.bundleURL.pathExtension == "app"
        let ratchet = !inApp ? nil : BuildStatePaths.current.applicationSupport
            .appending(path: Bundle.main.bundleIdentifier ?? "cmux-next", directoryHint: .isDirectory)
            .appending(path: "web-updates/pq-ratchet.json", directoryHint: .notDirectory)
        return WebUpdateKeys(json: Self.bundledJSON(inApp: inApp), ratchet: ratchet)
    }()
}

/// Why a web update was not taken.
nonisolated public enum WebUpdateRefusal: Error, Equatable, Sendable {
    case malformed(String)
    /// No signature by a trusted key.
    case unsigned
    case wrongChannel(String)
    /// The bundles need another native interface than this app's.
    case abiMismatch(update: Int, app: Int)
    /// Older than the web this app shipped with or than the last update it took.
    case notNewer
    /// The download or the unpacked tree does not match the pointer.
    case integrity(String)
    case transfer(String)
    /// The channel's switch file of web pieces refuses this update (`cmux app web-pieces
    /// refused`): it is never made active.
    case refusedBySwitchFile
    /// The pointer's staged rollout (hq RFD 0224, `rollout.pct`) does not cover this Mac yet:
    /// the app keeps the web it serves until a later pointer raises the share (why, from Rust).
    case staged(String)

    /// A refusal Rust answered (`{kind, detail}`, cmux-app-ffi src/updater/web_updates.rs).
    init(rust refusal: Any?) {
        let body = refusal as? [String: Any]
        let detail = body?["detail"] as? String ?? ""
        switch body?["kind"] as? String {
        case "wrongChannel": self = .wrongChannel(detail)
        case "integrity": self = .integrity(detail)
        case "malformed": self = .malformed(detail)
        case "staged": self = .staged(detail)
        case "unsigned": self = .unsigned
        default: self = .malformed("the updater library did not answer")
        }
    }
}

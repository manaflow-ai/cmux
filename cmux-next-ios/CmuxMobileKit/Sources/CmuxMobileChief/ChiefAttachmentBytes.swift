import CmuxMobileArtifacts
import CryptoKit
import Foundation

/// Attachment bytes this phone read from a Mac's Chief, by their SHA-256, for the app's run: every
/// new link makes a new ``ChiefDaemonBackend``, and each one read every photo of the newest page
/// from the Mac again (its own bytes were all it knew). Bytes are kept only under the hash they
/// really have, so a hash names the same bytes whichever Mac or conversation shows it. In memory
/// the bytes used longest ago leave first past ``byteLimit``; sign-out empties it
/// (``ChiefSession/discardTranscripts()``).
///
/// They are kept on disk too (`files`), for the launches after this one: in memory only, every
/// cold launch read each picture of the newest page whole from the Mac again, the ones this phone
/// had sent as well. On disk they are kept per `scope` (the account and the Mac: no other account
/// or Mac is shown them), inside the kept files' 512 MB (``KeptAttachmentCopies``), the least
/// recently shown leaving first; a read with no scope keeps and finds nothing there.
public final class ChiefAttachmentBytes: @unchecked Sendable {
    public static let shared = ChiefAttachmentBytes(files: .shared)
    public static let byteLimit = 64 * 1024 * 1024

    private let lock = NSLock()
    private let limit: Int
    private let files: KeptAttachmentCopies?
    private var kept: [String: Data] = [:]
    /// Hashes, the one used longest ago first.
    private var order: [String] = []
    private var total = 0
    /// The first bytes of files whose read stopped partway, by hash (``part(_:)``).
    private var parts: [String: Data] = [:]

    /// The scope the bytes of one account's Mac are kept under on disk; nil (no account or no Mac
    /// known): they are not kept there.
    public static func scope(accountID: String?, macID: String?) -> String? {
        guard let accountID, let macID else { return nil }
        return ArtifactThumbnailOwner.remote(accountID: accountID, macID: macID, resource: "chief")
    }

    /// `files`: where the bytes are kept for later launches; nil: this run only.
    public init(byteLimit: Int = ChiefAttachmentBytes.byteLimit, files: KeptAttachmentCopies? = nil) {
        limit = byteLimit
        self.files = files
    }

    /// The bytes of `hash`: this run's, else the ones kept on disk for `scope`.
    public func data(_ hash: String, scope: String? = nil) -> Data? {
        let held: Data? = lock.withLock {
            guard let data = kept[hash] else { return nil }
            if order.last != hash, let index = order.firstIndex(of: hash) {
                order.remove(at: index)
                order.append(hash)
            }
            return data
        }
        if let held { return held }
        // Checked against its hash when it was kept; mapped, so a large picture costs no read here.
        guard let scope, let data = files?.data(scope: scope, hash: hash) else { return nil }
        hold(data, hash: hash)
        return data
    }

    /// Keeps `data` when `hash` is its SHA-256 and it fits; anything else is not kept. With a
    /// `scope` it is kept on disk too, for that account and Mac.
    public func keep(_ data: Data, hash: String, scope: String? = nil) {
        guard !data.isEmpty, Self.sha256(data) == hash.lowercased() else { return }
        hold(data, hash: hash)
        guard let scope, let files, !files.holds(scope: scope, hash: hash) else { return }
        files.keep(data, scope: scope, hash: hash)
    }

    /// Keeps bytes known to be `hash`'s for this run, when they fit.
    private func hold(_ data: Data, hash: String) {
        guard data.count <= limit else { return }
        lock.withLock {
            guard kept[hash] == nil else { return }
            kept[hash] = data
            order.append(hash)
            total += data.count
            while total > limit, let oldest = order.first {
                order.removeFirst()
                total -= kept.removeValue(forKey: oldest)?.count ?? 0
            }
        }
    }

    /// The first bytes of `hash` a read brought before it stopped (a reply that timed out, a link
    /// that dropped): the next read asks for the rest only. On the cellular relay a 2 MB photo
    /// was asked for whole again after every failure (2026-12-11), 33 times in one session.
    public func part(_ hash: String) -> Data? {
        lock.withLock { parts[hash] }
    }

    /// Keeps the first bytes of `hash` (none: forgets them). Parts together stay within the
    /// limit; the others leave first, since `hash` is the one being read.
    public func keepPart(_ data: Data?, hash: String) {
        lock.withLock {
            guard let data, !data.isEmpty, data.count <= limit else {
                parts[hash] = nil
                return
            }
            parts[hash] = data
            var held = parts.values.reduce(0) { $0 + $1.count }
            for other in parts.keys.sorted() where held > limit && other != hash {
                held -= parts.removeValue(forKey: other)?.count ?? 0
            }
        }
    }

    public func removeAll() {
        lock.withLock {
            kept = [:]
            order = []
            total = 0
            parts = [:]
        }
        files?.clear()
    }

    /// Bytes kept now (tests).
    var byteCount: Int { lock.withLock { total } }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

import CryptoKit
import Foundation

/// Attachment bytes this phone read from a Mac's Chief, by their SHA-256, for the app's run: every
/// new link makes a new ``ChiefDaemonBackend``, and each one read every photo of the newest page
/// from the Mac again (its own bytes were all it knew). Bytes are kept only under the hash they
/// really have, so a hash names the same bytes whichever Mac or conversation shows it. In memory
/// only, the bytes used longest ago leave first past ``byteLimit``; sign-out empties it
/// (``ChiefSession/discardTranscripts()``).
public final class ChiefAttachmentBytes: @unchecked Sendable {
    public static let shared = ChiefAttachmentBytes()
    public static let byteLimit = 64 * 1024 * 1024

    private let lock = NSLock()
    private let limit: Int
    private var kept: [String: Data] = [:]
    /// Hashes, the one used longest ago first.
    private var order: [String] = []
    private var total = 0
    /// The first bytes of files whose read stopped partway, by hash (``part(_:)``).
    private var parts: [String: Data] = [:]

    public init(byteLimit: Int = ChiefAttachmentBytes.byteLimit) {
        limit = byteLimit
    }

    public func data(_ hash: String) -> Data? {
        lock.withLock {
            guard let data = kept[hash] else { return nil }
            if order.last != hash, let index = order.firstIndex(of: hash) {
                order.remove(at: index)
                order.append(hash)
            }
            return data
        }
    }

    /// Keeps `data` when `hash` is its SHA-256 and it fits; anything else is not kept.
    public func keep(_ data: Data, hash: String) {
        guard data.count <= limit, Self.sha256(data) == hash.lowercased() else { return }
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
    }

    /// Bytes kept now (tests).
    var byteCount: Int { lock.withLock { total } }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Messages the phone sent that the other side has not taken yet, kept on disk with their media,
/// so one is not lost when the app is closed under it (Aziz, 2026-12-11: "we should keep them so
/// that the user doesn't lose them, including the media it comes with. For each chief. Up to a
/// certain reasonable capacity.").
///
/// One folder per signed-in account (signed out: nothing is kept). An entry is a message as its
/// owner encodes it (`payload`), the conversation it is for (`key`), and its media as files beside
/// the index. Whoever sends resends an entry under its own id, which the receiver answers with the
/// copy it has, so a message that did arrive is never posted twice.
///
/// Capacity, per conversation (`key`: each Chief has its own room, Aziz, 2026-12-11: "For each
/// chief"): ``messageLimit`` messages and ``byteLimit`` bytes of media.
/// A new message there is no room for is refused (``room(for:mediaBytes:messages:)``, asked by its sender
/// before the message leaves the composer, so it stays there with a notice). Nothing kept is ever
/// let go to make room, neither a waiting message nor one that failed: what is kept leaves only
/// when the other side has it or the person deletes it (Aziz: never lose a message silently).
///
/// Chief keeps its outbox here (`ChiefSendOutbox`). Any other sender can: the store knows nothing
/// of what a payload is.
public final class UnsentStore: @unchecked Sendable {
    public struct Blob: Codable, Equatable, Sendable {
        /// The owner's name for it (an attachment's id).
        public var name: String
        public var byteCount: Int
        /// Its file in the account's folder.
        var file: String
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var id: String
        public var key: String
        public var payload: Data
        public var at: Date
        public var blobs: [Blob]
        /// Why it is not delivered (the other side refused it, or it waited too long): shown
        /// with Try Again and not sent again by itself.
        public var failure: String?
        /// Its media is gone (a file missing on disk): the text is what is left.
        public var lostMedia: Bool
    }

    /// Whether one more message fits a conversation's room (``room(for:mediaBytes:messages:)``).
    public enum Room: Sendable, Equatable {
        case ok
        /// As many messages are kept for it as its room holds.
        case messagesFull
        /// Its kept media and this message's are over its room.
        case mediaFull
        /// This message's own media is over the whole room: it never fits.
        case tooLarge
    }

    public static let messageLimit = 50
    public static let byteLimit = 200 * 1024 * 1024

    private let root: URL
    private let messageLimit: Int
    private let byteLimit: Int
    private let lock = NSLock()
    private var account: String?
    private var entries: [Entry] = []
    private let files = DispatchQueue(label: "dev.cmux.mobile.unsent", qos: .utility)

    public init(directory: URL, messageLimit: Int = UnsentStore.messageLimit, byteLimit: Int = UnsentStore.byteLimit) {
        root = directory
        self.messageLimit = messageLimit
        self.byteLimit = byteLimit
    }

    /// The store in Application Support/`name`.
    public static func inApplicationSupport(_ name: String) -> UnsentStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return UnsentStore(directory: base.appending(path: name, directoryHint: .isDirectory))
    }

    // MARK: Account

    /// The account whose messages are kept and read from now on (nil: signed out, nothing kept).
    public func activate(account: String?) {
        lock.withLock {
            guard self.account != account else { return }
            self.account = account
            entries = account.map { Self.readIndex(folder(of: $0)) } ?? []
        }
    }

    public var activeAccount: String? { lock.withLock { account } }

    private func folder(of account: String) -> URL {
        let name = SHA256.hash(data: Data(account.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: name, directoryHint: .isDirectory)
    }

    // MARK: Reading

    /// The messages kept for `key`, oldest first.
    public func entries(for key: String) -> [Entry] {
        lock.withLock { entries.filter { $0.key == key } }
    }

    public func entry(_ id: String) -> Entry? {
        lock.withLock { entries.first { $0.id == id } }
    }

    /// How many messages are kept, and the bytes of their media.
    public var usage: (messages: Int, bytes: Int) {
        lock.withLock { (entries.count, Self.bytes(entries)) }
    }

    /// How many messages are kept for `key`, and the bytes of their media.
    public func usage(for key: String) -> (messages: Int, bytes: Int) {
        lock.withLock {
            let own = entries.filter { $0.key == key }
            return (own.count, Self.bytes(own))
        }
    }

    /// Whether a new message for `key` with `mediaBytes` of media fits its room.
    public func room(for key: String, mediaBytes: Int, messages: Int = 1) -> Room {
        lock.withLock { room(key, mediaBytes, messages) }
    }

    /// ``room(for:mediaBytes:messages:)`` under the lock.
    private func room(_ key: String, _ mediaBytes: Int, _ messages: Int = 1) -> Room {
        guard mediaBytes <= byteLimit else { return .tooLarge }
        let own = entries.filter { $0.key == key }
        if own.count + messages > messageLimit { return .messagesFull }
        if mediaBytes > 0, Self.bytes(own) + mediaBytes > byteLimit { return .mediaFull }
        return .ok
    }

    /// A kept blob's bytes (mapped, not copied, where the system can), or nil when it is gone.
    public func data(of blob: Blob) -> Data? {
        guard let folder = lock.withLock({ account.map(folder(of:)) }) else { return nil }
        // Behind the writes: a blob kept a moment ago is on disk when this reads it.
        return files.sync { try? Data(contentsOf: folder.appending(path: blob.file), options: .mappedIfSafe) }
    }

    // MARK: Writing

    /// Keeps a message (again: its payload and time are replaced, a failure cleared; its media
    /// is written once). Returns false when nothing is kept: signed out, or a new message its
    /// conversation has no room for (``room(for:mediaBytes:messages:)``). Nothing kept is ever let go to
    /// make room.
    @discardableResult
    public func keep(id: String, key: String, payload: Data, at: Date = Date(), media: [(name: String, data: Data)]) -> Bool {
        lock.withLock {
            guard let account else { return false }
            let folder = folder(of: account)
            if let index = entries.firstIndex(where: { $0.id == id }) {
                entries[index].payload = payload
                entries[index].failure = nil
            } else {
                // No room: the new message is not kept, and nothing kept is let go for it. Its
                // sender asked ``room(for:mediaBytes:messages:)`` first and still has the message.
                guard room(key, media.reduce(0) { $0 + $1.data.count }) == .ok else { return false }
                var blobs: [Blob] = []
                var writes: [(String, Data)] = []
                for (offset, item) in media.enumerated() {
                    let file = "\(Self.fileStem(id))-\(offset)"
                    blobs.append(Blob(name: item.name, byteCount: item.data.count, file: file))
                    writes.append((file, item.data))
                }
                entries.append(Entry(id: id, key: key, payload: payload, at: at, blobs: blobs, failure: nil, lostMedia: false))
                let pendingWrites = writes
                files.async { Self.write(pendingWrites, in: folder) }
            }
            persist(folder, removing: [])
            return true
        }
    }

    /// The message is not delivered and waits for Try Again (nil: it is on its way again).
    public func setFailure(_ id: String, _ failure: String?) {
        lock.withLock {
            guard let account, let index = entries.firstIndex(where: { $0.id == id }), entries[index].failure != failure else { return }
            entries[index].failure = failure
            persist(folder(of: account), removing: [])
        }
    }

    /// The other side has it, or it was deleted: it and its media leave the phone.
    public func remove(_ id: String) {
        lock.withLock {
            guard let account, let index = entries.firstIndex(where: { $0.id == id }) else { return }
            let removed = entries.remove(at: index).blobs.map(\.file)
            persist(folder(of: account), removing: removed)
        }
    }

    /// Sign-out: every account's kept messages and media leave the phone.
    public func removeAll() {
        lock.withLock {
            account = nil
            entries = []
        }
        let root = root
        files.async { try? FileManager.default.removeItem(at: root) }
    }

    /// Waits for every write asked for so far (tests, and before the app is suspended).
    public func flush() { files.sync {} }

    // MARK: Capacity

    private static func bytes(_ entries: [Entry]) -> Int {
        entries.reduce(0) { $0 + $1.blobs.reduce(0) { $0 + $1.byteCount } }
    }

    // MARK: Files

    private static let indexName = "index.json"

    /// A file name of `id`: ids are the sender's, not all of them fit a path.
    private static func fileStem(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    /// Writes the index as it is now and deletes `removing`, in the order asked.
    private func persist(_ folder: URL, removing: [String]) {
        let snapshot = entries
        files.async {
            let manager = FileManager.default
            for file in removing { try? manager.removeItem(at: folder.appending(path: file)) }
            if snapshot.isEmpty {
                try? manager.removeItem(at: folder)
                return
            }
            Self.prepare(folder)
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: folder.appending(path: Self.indexName), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private static func write(_ blobs: [(String, Data)], in folder: URL) {
        prepare(folder)
        for (file, data) in blobs {
            try? data.write(to: folder.appending(path: file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// The account's folder, out of the device's backups: unsent messages are for this phone only.
    private static func prepare(_ folder: URL) {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = folder
        try? folder.setResourceValues(values)
    }

    private static func readIndex(_ folder: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: folder.appending(path: indexName)) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
}

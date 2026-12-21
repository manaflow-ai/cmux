import Foundation

/// What the app knew when it last went to the background, for the Share extension: whether it is
/// signed in and paired, its Macs and whether each was online, and every place to send to. The
/// extension has no link of its own; it shows this list and says when it may be stale.
public struct ShareSnapshot: Codable, Sendable, Equatable {
    public static let version = 1

    public enum Account: String, Codable, Sendable {
        /// No account on this phone: sharing asks to sign in first.
        case signedOut
        /// Signed in with no Mac paired: sharing asks to pair one.
        case noMac
        /// Signed in with a Mac.
        case ready
    }

    public struct Mac: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        public var isOnline: Bool

        public init(id: String, name: String, isOnline: Bool) {
            self.id = id
            self.name = name
            self.isOnline = isOnline
        }
    }

    public var version: Int
    public var account: Account
    /// The signed-in user's id: a job names it, and the app sends no job of another account.
    public var userID: String?
    public var macs: [Mac]
    public var destinations: [ShareDestination]
    public var writtenAt: Date
    /// The app's accent, so the sheet's send button is the app's (nil: the system's).
    public var look: Look?

    /// The app's accent fill and the ink on it, as `#RRGGBB` for light and dark.
    public struct Look: Codable, Sendable, Equatable {
        public var accentLight: String
        public var accentDark: String
        public var onAccentLight: String
        public var onAccentDark: String

        public init(accentLight: String, accentDark: String, onAccentLight: String, onAccentDark: String) {
            self.accentLight = accentLight
            self.accentDark = accentDark
            self.onAccentLight = onAccentLight
            self.onAccentDark = onAccentDark
        }
    }

    public init(account: Account, userID: String?, macs: [Mac], destinations: [ShareDestination], writtenAt: Date = Date(),
                look: Look? = nil) {
        version = Self.version
        self.look = look
        self.account = account
        self.userID = userID
        self.macs = macs
        self.destinations = destinations
        self.writtenAt = writtenAt
    }

    /// Nothing written yet (the app never ran with this build): the extension asks to open cmux once.
    public static let empty = ShareSnapshot(account: .signedOut, userID: nil, macs: [], destinations: [], writtenAt: .distantPast)

    /// Whether `destination`'s Mac was online (Chief with no Mac: yes, Cloud Chief has none).
    public func isOnline(_ destination: ShareDestination) -> Bool {
        guard let macID = destination.macID else { return true }
        return macs.first { $0.id == macID }?.isOnline ?? false
    }

    /// Whether no Mac was online: the extension says the send waits for one.
    public var allMacsOffline: Bool { !macs.isEmpty && !macs.contains(where: \.isOnline) }
}

/// The snapshot's file in the App Group: written atomically by the app, read by the extension.
public struct ShareSnapshotStore: Sendable {
    public let file: URL

    public init(directory: URL) {
        file = directory.appendingPathComponent("ShareSnapshot.json")
    }

    public func read() -> ShareSnapshot? {
        guard let data = try? Data(contentsOf: file),
              let snapshot = try? ShareFiles.decoder.decode(ShareSnapshot.self, from: data),
              snapshot.version == ShareSnapshot.version else { return nil }
        return snapshot
    }

    /// Writes `snapshot` when it differs from the file's (the app writes on each trip to the background).
    @discardableResult
    public func write(_ snapshot: ShareSnapshot) throws -> Bool {
        if var old = read() {
            old.writtenAt = snapshot.writtenAt
            if old == snapshot { return false }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ShareFiles.encoder.encode(snapshot).write(to: file, options: ShareFiles.untilFirstUnlock)
        return true
    }

    /// Sign-out: no account's chats stay for the extension.
    public func remove() {
        try? FileManager.default.removeItem(at: file)
    }
}

enum ShareFiles {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()

    /// The snapshot and recents: atomic, readable once the phone was unlocked after boot.
    static var untilFirstUnlock: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        [.atomic]
        #endif
    }

    /// A job: atomic and written only while the phone is unlocked (complete protection), so a job
    /// file can only come from a share the person made on an unlocked phone.
    static var whileUnlocked: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtection]
        #else
        [.atomic]
        #endif
    }
}

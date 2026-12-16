import Foundation
#if canImport(os)
import os
#endif

/// A Mac's chat list as its hub last held it, kept on disk per account and Mac so a relaunch
/// follows the list from where the last run left it instead of reading it whole again
/// (`AcpmuxHub+ListDisk.swift`; Aziz, 2026-12-11: the chat list read once, "since" after a
/// reconnect, "disk copy across relaunches").
///
/// One JSON file a Mac in the app's Caches folder (`chat-lists/<account>--<mac>.json`): the rows
/// the hub held (at most its cap, ``AcpmuxSessionCap/limit``), the list position they are current
/// to and the name the Mac's phone host knows the list by. The file says inside whose it is; one
/// that names another account or Mac, another format, or that does not parse, is no copy.
/// Sign-out deletes the folder (`AccountSignOut`), and nothing asked for before it is written after.
///
/// Reads and writes run on one serial queue, never the main thread: a list of 1,024 rows is
/// about 3 MB of text. A save waits ``writeDelay`` and the newest one wins, so a link that comes
/// and goes writes the list once, not once a reconnect; a kill inside the wait leaves the copy
/// before, which is whole by itself (its rows and its position are of one moment).
public final class AcpmuxListDisk: @unchecked Sendable { // crash-allow: lock-guarded
    /// One Mac's list for one account.
    public struct Entry: Codable, Equatable, Sendable {
        public var version: Int
        public var account: String
        public var mac: String
        /// The name the Mac's phone host knows this list by (`_cmuxFollow.holder`).
        public var holder: String
        /// The daemon run and list position the rows are current to (``AcpmuxListCursor``).
        public var epoch: String
        public var seq: Double
        /// Every chat of the Mac was among the rows.
        public var whole: Bool
        public var savedAt: Date
        public var rows: [AcpmuxSession]
    }

    /// 2: a row says whether a chat list shows it (``AcpmuxSession/listed``).
    public static let formatVersion = 2
    let directory: URL?
    let writeDelay: DispatchTimeInterval
    private let queue = DispatchQueue(label: "dev.cmux.mobile.chat-list-disk", qos: .utility)
    /// Saves waiting for their write, by file, and the sign-outs so far (a save asked for before
    /// one is never written after it).
    private let state = OSAllocatedUnfairLock(initialState: (pending: [URL: Entry](), generation: 0))

    /// `directory` nil keeps nothing (previews, a hub with no copy).
    public init(directory: URL?, writeDelay: DispatchTimeInterval = .seconds(2)) {
        self.directory = directory
        self.writeDelay = writeDelay
    }

    /// The app's one store (sign-out empties it).
    public static let standard = AcpmuxListDisk(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("chat-lists", isDirectory: true))

    /// The file an account's list of a Mac is kept in.
    static func file(in directory: URL, account: String, mac: String) -> URL {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = { (part: String) in String(part.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }) }
        return directory.appendingPathComponent("\(safe(account))--\(safe(mac)).json")
    }

    /// The list kept for `account`'s `mac`, as last saved (a save still waiting counts). Blocks on
    /// the file: call it off the main thread.
    public func load(account: String, mac: String) -> Entry? {
        guard let directory, !account.isEmpty, !mac.isEmpty else { return nil }
        let file = Self.file(in: directory, account: account, mac: mac)
        if let waiting = state.withLock({ $0.pending[file] }) { return waiting }
        return queue.sync {
            guard let data = try? Data(contentsOf: file), let entry = try? JSONDecoder().decode(Entry.self, from: data),
                  entry.version == Self.formatVersion, entry.account == account, entry.mac == mac,
                  !entry.holder.isEmpty, !entry.epoch.isEmpty else { return nil }
            return entry
        }
    }

    /// Keeps `entry` as its Mac's list. `now`: written at once (the app goes to the background),
    /// else after ``writeDelay``, the newest save winning.
    public func save(_ entry: Entry, now: Bool = false) {
        guard let directory, !entry.account.isEmpty, !entry.mac.isEmpty else { return }
        let file = Self.file(in: directory, account: entry.account, mac: entry.mac)
        let generation = state.withLock { state -> Int in
            state.pending[file] = entry
            return state.generation
        }
        let write: @Sendable () -> Void = { [weak self] in self?.write(file, generation: generation) }
        if now { queue.async { write() } } else { queue.asyncAfter(deadline: .now() + writeDelay) { write() } }
    }

    /// No list is kept for `account`'s `mac` (a list read began: the copy is of the list before).
    public func forget(account: String, mac: String) {
        guard let directory, !account.isEmpty, !mac.isEmpty else { return }
        let file = Self.file(in: directory, account: account, mac: mac)
        state.withLock { $0.pending[file] = nil }
        queue.async { try? FileManager.default.removeItem(at: file) }
    }

    /// Sign-out: no account's list stays, and no save asked for before now is written.
    public func removeAll() {
        state.withLock { state in
            state.pending = [:]
            state.generation += 1
        }
        guard let directory else { return }
        // After any write under way, so it cannot put a file back.
        queue.sync { try? FileManager.default.removeItem(at: directory) }
    }

    /// Returns once every save and removal asked for so far is on disk (tests, the background).
    public func flush() {
        let (files, generation) = state.withLock { (Array($0.pending.keys), $0.generation) }
        queue.sync { for file in files { write(file, generation: generation) } }
    }

    /// On `queue`: writes the save waiting for `file`, if one still waits.
    private func write(_ file: URL, generation: Int) {
        guard let entry = state.withLock({ state -> Entry? in
            guard state.generation == generation else { return nil }
            return state.pending.removeValue(forKey: file)
        }), let data = try? JSONEncoder().encode(entry) else { return }
        #if canImport(Darwin)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: options)
    }
}

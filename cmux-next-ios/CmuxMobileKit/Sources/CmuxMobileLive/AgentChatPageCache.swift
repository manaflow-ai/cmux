import CmuxMobileAgentChat
import Foundation

/// Which log a chat's kept pages were read from. Pages of another version are deleted, never shown.
public struct ChatPagesVersion: Sendable, Equatable, Codable {
    /// The acpmux session: a tab bound to another session keeps none of the old one's pages.
    public var sessionID: String
    /// The Mac's count of changes to lines already written (`logStamp` of `_acpmux/attach` and
    /// `_acpmux/events`, acpmux `Store::log_stamp`): it moves when history is rewritten.
    public var stamp: Int
    /// What the pages were asked for (kinds, tool output cut, joined chunks): pages read another
    /// way hold other records.
    public var shape: String

    public init(sessionID: String, stamp: Int, shape: String) {
        self.sessionID = sessionID
        self.stamp = stamp
        self.shape = shape
    }
}

/// One kept page: every record the chat shows whose first seq is in `lo..<hi`, in one file. Or,
/// for the middle of a turn longer than a page, its prompt alone (`lo` is the prompt's seq): the
/// chat shows such a turn from its prompt and its newest records, and never reads the records
/// between (`AcpmuxSessionSource+TurnStart.swift`).
struct ChatPageSpan: Sendable, Equatable, Codable {
    /// The first seq of its oldest record (0 with `start`).
    var lo: Int
    /// The `beforeSeq` it was read for.
    var hi: Int
    var bytes: Int
    /// The Mac holds nothing older: the chat's start.
    var start: Bool
}

/// One chat's pages on disk (`manifest.json` beside them). `spans` ascend by `hi` and never overlap.
struct ChatPagesManifest: Sendable, Equatable, Codable {
    var version: ChatPagesVersion
    /// The session's `createdAt` as a page said it: a chat made again under the same id is another chat.
    var createdAt: Double?
    /// When the chat was last opened: the chats opened longest ago are deleted first.
    var openedAt: Date
    var spans: [ChatPageSpan]

    var bytes: Int { spans.reduce(0) { $0 + $1.bytes } }

    /// The span that holds the records just before `cursor` (`lo < cursor <= hi`).
    func covering(_ cursor: Int) -> Int? {
        var low = 0, high = spans.count
        while low < high {
            let mid = (low + high) / 2
            if spans[mid].hi < cursor { low = mid + 1 } else { high = mid }
        }
        guard low < spans.count, spans[low].lo < cursor else { return nil }
        return low
    }
}

/// Older pages of agent chats, kept on disk so scrolling up reads them without the Mac
/// (Aziz, 2026-12-11: "fetch all pages, not just the last one (in order of bottom to top) and
/// keep them ready on disk so that the user has to wait for new pages less often").
///
/// - Where: the app's Caches, one folder per chat (account, Mac and tab: `AgentTranscriptCache.key`).
///   It is data the Mac can send again, so iOS may delete it when the phone is short of space;
///   a page whose file is gone is read from the Mac as before.
/// - What: the raw records of each page as the Mac sent them (text; a picture is a reference the
///   chat reads on its own, never part of a page).
/// - Version: ``ChatPagesVersion``. Every call names it; a chat whose kept pages have another
///   one starts empty.
/// - Bounds: every chat together keeps at most `totalBytes`; past it, pages of the chats not in
///   use go, the chat opened longest ago first, each from its oldest page. A chat in
///   use (``use(_:now:)``) is never deleted or cut, and may grow to `openChatBytes` while the phone
///   keeps `freeFloor` free; when it closes (``release(_:)``) it is trimmed like the rest.
/// - Sign-out deletes everything (``removeAll()``).
public actor AgentChatPageCache {
    public static let standard = AgentChatPageCache.inCaches("agent-chat-pages")

    public nonisolated let directory: URL
    public nonisolated let totalBytes: Int
    public nonisolated let openChatBytes: Int
    public nonisolated let freeFloor: Int64
    private let freeBytes: @Sendable (URL) -> Int64?
    /// This run's manifests, by folder name.
    private var manifests: [String: ChatPagesManifest] = [:]
    /// The chats open now, by folder name, and when each was opened.
    private var inUse: [String: Date] = [:]
    /// Sign-out deleted everything and no chat was opened since: nothing is written.
    private var signedOut = false
    /// How far down each chat was found whole from an anchor, so the next ask does not walk again.
    private var walked: [String: (anchor: Int, cursor: Int)] = [:]

    public init(directory: URL, totalBytes: Int = 512 << 20, openChatBytes: Int = 4 << 30, freeFloor: Int64 = 2 << 30,
                freeBytes: @escaping @Sendable (URL) -> Int64? = AgentChatPageCache.volumeFreeBytes) {
        self.directory = directory
        self.totalBytes = totalBytes
        self.openChatBytes = openChatBytes
        self.freeFloor = freeFloor
        self.freeBytes = freeBytes
    }

    public static func inCaches(_ name: String) -> AgentChatPageCache {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return AgentChatPageCache(directory: base.appending(path: name, directoryHint: .isDirectory))
    }

    /// What the volume of `url` can still take, nil when it does not say.
    public static let volumeFreeBytes: @Sendable (URL) -> Int64? = { url in
        let folder = url.deletingLastPathComponent().path
        let free = (try? FileManager.default.attributesOfFileSystem(forPath: folder))?[.systemFreeSize] as? NSNumber
        return free?.int64Value
    }

    /// A page off disk: its records oldest first, and whether older ones exist.
    public struct Page: Sendable, Equatable {
        public var records: [JSONValue]
        public var hasMore: Bool
    }

    /// What the read-ahead does next.
    public enum Next: Sendable, Equatable {
        /// Read the page before this seq from the Mac.
        case fetch(before: Int)
        /// Everything before the anchor is on disk, back to the chat's start.
        case whole
    }

    // MARK: In use

    /// The chat is open: its pages are not deleted or cut until ``release(_:)``.
    public func use(_ key: String, now: Date = Date()) {
        let name = Self.safeName(key)
        inUse[name] = now
        signedOut = false
        if var manifest = manifest(name) {
            manifest.openedAt = now
            manifests[name] = manifest
            save(name)
        }
        // What an earlier run left over the cap (it ended with a chat open) goes now.
        trim()
    }

    /// The chat closed: its pages may go like any other's, and the folder is trimmed to `totalBytes`.
    public func release(_ key: String) {
        inUse[Self.safeName(key)] = nil
        trim()
    }

    /// Whether the chat may keep another page: under its ceiling, with the phone's free floor left.
    public func hasRoom(_ key: String) -> Bool {
        let name = Self.safeName(key)
        if (manifest(name)?.bytes ?? 0) >= openChatBytes { return false }
        if let free = freeBytes(directory), free < freeFloor { return false }
        return true
    }

    // MARK: Reading and writing

    /// Where the read-ahead goes on from `anchor` (the oldest seq the chat shows): the first seq
    /// below it that is not on disk.
    public func next(_ key: String, version: ChatPagesVersion, from anchor: Int) -> Next {
        let name = Self.safeName(key)
        let manifest = ensure(name, version)
        var cursor = anchor
        if let done = walked[name], done.anchor == anchor { cursor = min(cursor, done.cursor) }
        while cursor > 0, let index = manifest.covering(cursor) {
            let span = manifest.spans[index]
            if span.start { cursor = 0 } else { cursor = span.lo }
        }
        walked[name] = (anchor, cursor)
        return cursor > 0 ? .fetch(before: cursor) : .whole
    }

    /// The page before `before`, nil when it is not on disk (or its file is gone, or a record on
    /// disk runs across `before`: joined at another cut than the reader's).
    public func read(_ key: String, version: ChatPagesVersion, before: Int) -> Page? {
        let name = Self.safeName(key)
        var manifest = ensure(name, version)
        var cursor = before
        while cursor > 0, let index = manifest.covering(cursor) {
            let span = manifest.spans[index]
            guard let data = try? Data(contentsOf: file(name, span.hi)), case .array(let all)? = JSONValue(jsonData: data) else {
                // iOS deleted it (Caches), or it does not parse: the span is gone.
                manifest.spans.remove(at: index)
                manifests[name] = manifest
                walked[name] = nil
                save(name)
                return nil
            }
            var records = all
            if cursor < span.hi {
                let edge = Double(cursor)
                if all.contains(where: { (Self.firstSeq($0) ?? edge) < edge && ($0["seq"]?.numberValue ?? 0) >= edge }) { return nil }
                records = all.filter { (Self.firstSeq($0) ?? 0) < edge }
            }
            // A span with no record before the cursor (the Mac shows none there) leads to the one under it.
            if !records.isEmpty || span.start { return Page(records: records, hasMore: !span.start) }
            cursor = span.lo
        }
        return nil
    }

    /// Keeps the page read from the Mac for `before`: `records` oldest first, `hasMore` as the Mac
    /// said. Returns the bytes written (0: it was on disk already, or it cannot be kept).
    @discardableResult
    public func write(_ key: String, version: ChatPagesVersion, before: Int, records: [JSONValue], hasMore: Bool,
                      createdAt: Double? = nil, now: Date = Date()) -> Int {
        // A page that lands after sign-out deleted everything is not written back.
        guard !signedOut else { return 0 }
        let name = Self.safeName(key)
        var manifest = ensure(name, version, now: now)
        if let createdAt {
            if let had = manifest.createdAt, had != createdAt {
                wipe(name)
                manifest = ensure(name, version, now: now)
            }
            manifest.createdAt = createdAt
            manifests[name] = manifest
        }
        guard before > 0, manifest.covering(before) == nil else { return 0 }
        var kept = records
        var lo = hasMore ? Int(records.first.flatMap(Self.firstSeq) ?? Double(before)) : 0
        guard lo < before else { return 0 }
        // The span under it may reach into this page: its records are on disk already.
        let above = manifest.spans.firstIndex { $0.hi >= before } ?? manifest.spans.count
        if above > 0, manifest.spans[above - 1].hi > lo {
            let floor = Double(manifest.spans[above - 1].hi)
            if records.contains(where: { (Self.firstSeq($0) ?? floor) < floor && ($0["seq"]?.numberValue ?? 0) >= floor }) { return 0 }
            kept = records.filter { (Self.firstSeq($0) ?? floor) >= floor }
            lo = Int(floor)
        }
        guard let data = try? JSONEncoder().encode(kept) else { return 0 }
        let folder = self.folder(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file(name, before), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            return 0
        }
        manifest.spans.insert(ChatPageSpan(lo: lo, hi: before, bytes: data.count, start: !hasMore && lo == 0), at: above)
        manifests[name] = manifest
        save(name)
        return data.count
    }

    /// The version of the pages kept for `key`, when they are session `sessionID`'s and were read
    /// in one of `shapes`: what a reader with no link reads them as (the Mac cannot say its log's
    /// stamp now; the next attach does, and pages of another stamp are deleted then). Nil when
    /// nothing is kept, or what is kept is another session's (the tab was bound to another chat)
    /// or was read another way.
    public func keptVersion(_ key: String, sessionID: String, shapes: [String]) -> ChatPagesVersion? {
        guard let manifest = manifest(Self.safeName(key)), !manifest.spans.isEmpty,
              manifest.version.sessionID == sessionID, shapes.contains(manifest.version.shape) else { return nil }
        return manifest.version
    }

    /// Deletes one chat's pages: its log was rewritten under them (history that arrived after a
    /// move), so none may be shown again, with or without a link.
    public func remove(_ key: String) {
        wipe(Self.safeName(key))
    }

    /// Deletes every chat's pages (sign-out).
    public func removeAll() {
        manifests = [:]
        walked = [:]
        inUse = [:]
        signedOut = true
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Trimming

    /// Brings the folder back to `totalBytes`: pages of the chats not in use go, the chat opened
    /// longest ago first, each from its oldest page.
    public func trim() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var total = 0
        var closed: [(name: String, openedAt: Date)] = []
        for name in names {
            guard let manifest = manifest(name) else {
                if inUse[name] == nil { try? FileManager.default.removeItem(at: folder(name)) }
                continue
            }
            total += manifest.bytes
            if inUse[name] == nil { closed.append((name, manifest.openedAt)) }
        }
        closed.sort { $0.openedAt < $1.openedAt }
        for chat in closed where total > totalBytes {
            guard var manifest = manifests[chat.name] else { continue }
            // Its oldest pages go first: the newest are the ones a reader reaches first.
            while total > totalBytes, let oldest = manifest.spans.first {
                try? FileManager.default.removeItem(at: file(chat.name, oldest.hi))
                manifest.spans.removeFirst()
                total -= oldest.bytes
            }
            walked[chat.name] = nil
            if manifest.spans.isEmpty {
                wipe(chat.name)
            } else {
                manifests[chat.name] = manifest
                save(chat.name)
            }
        }
    }

    // MARK: State (tests and the Developer screen)

    /// Bytes kept for `key`.
    public func bytes(_ key: String) -> Int { manifest(Self.safeName(key))?.bytes ?? 0 }

    /// Pages kept for `key`.
    public func pages(_ key: String) -> Int { manifest(Self.safeName(key))?.spans.count ?? 0 }

    /// Bytes kept for every chat.
    public func bytesOnDisk() -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.reduce(0) { $0 + (manifest($1)?.bytes ?? 0) }
    }

    // MARK: Files

    private func ensure(_ name: String, _ version: ChatPagesVersion, now: Date = Date()) -> ChatPagesManifest {
        if let manifest = manifest(name), manifest.version == version { return manifest }
        wipe(name)
        let manifest = ChatPagesManifest(version: version, createdAt: nil, openedAt: inUse[name] ?? now, spans: [])
        manifests[name] = manifest
        return manifest
    }

    private func manifest(_ name: String) -> ChatPagesManifest? {
        if let manifest = manifests[name] { return manifest }
        guard let data = try? Data(contentsOf: folder(name).appending(path: "manifest.json")),
              let manifest = try? JSONDecoder().decode(ChatPagesManifest.self, from: data) else { return nil }
        manifests[name] = manifest
        return manifest
    }

    private func save(_ name: String) {
        guard let manifest = manifests[name], let data = try? JSONEncoder().encode(manifest) else { return }
        try? FileManager.default.createDirectory(at: folder(name), withIntermediateDirectories: true)
        try? data.write(to: folder(name).appending(path: "manifest.json"),
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func wipe(_ name: String) {
        manifests[name] = nil
        walked[name] = nil
        try? FileManager.default.removeItem(at: folder(name))
    }

    private func folder(_ name: String) -> URL { directory.appending(path: name, directoryHint: .isDirectory) }

    private func file(_ name: String, _ hi: Int) -> URL { folder(name).appending(path: "p-\(hi).json") }

    /// Where a record starts in the log (`AcpmuxSessionSource.firstSeq`): joined chunks start at their first.
    static func firstSeq(_ record: JSONValue) -> Double? {
        record["msg"]?["_joinedFrom"]?.numberValue ?? record["seq"]?.numberValue
    }

    static func safeName(_ key: String) -> String {
        let safe = key.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? String($0) : "_" }.joined()
        return safe.isEmpty ? "default" : safe
    }
}

import CmuxNextCompat
public import CmuxNextSettings
import CryptoKit
public import Foundation

/// The disk tier under ``AgentPaneTailCache`` (and, with its own folder, ``AgentPaneChatSnapshots``): each chat's kept tail as one small JSON file, so a
/// chat opened from the sidebar or a link draws its last read rows before acpmux's attach answers,
/// also right after the app restarted, when the memory tier is empty (Leo, 2026-11-05: "there's
/// stuff opening up subagents or opening up other sessions. Those need to be fast. There's no
/// reason for them to have a delay, even under load.").
///
/// Every disk touch runs on one serial utility queue, never on the main thread: a save is handed
/// a value and encodes on the queue, a read is awaited holding no thread. Saves of one chat
/// coalesce (a save a newer one replaced before it ran is skipped), and reads queue behind the
/// saves made before them, so a read sees the newest tail handed over.
///
/// Bounded by bytes, not by a count of chats: files of at most ``AgentPaneTailCache/bytes`` each,
/// at most ``files`` of them, adding up to at most ``totalBytes`` (20 MiB, the old worst case of
/// twenty full files). A trim keeps each, newest first, that still fits; an older, smaller one stays. Twenty files
/// kept the twenty chats written last, and a big chat that streams writes every few seconds, so a
/// quiet small chat fell out and opened cold after a restart while the big one drew at once (Leo,
/// 2026-11-13: "why cant small ones be faster too?"). By bytes, a small chat costs what it holds.
/// A file over the bound, or one that does not decode as a tail, is removed and read as none.
/// File names are a hash of the session id, so no id names a path. ``clear()`` (sign-out) removes
/// the whole folder. The app has one per folder, from ``AgentPaneStateFiles/tails(in:)``, so the
/// quit awaits its queued saves with the other state files' (#36492 review F3).
///
/// Saves wait ``persistWindow`` for newer ones: every chat snapshot puts its drawn copy and hands its
/// chat's whole tail over again (App.tsx `watchChatSnapshot`, at most every 10 s per chat on screen),
/// and with a 0.25 s (tails) or 0.02 s (copies) window each was a fresh file of up to 256 KiB with an
/// fsync. On a Mac with about twenty live chats these were the largest writer in a 2.1 GB, 50 min
/// disk-writes report (cmux#85350). This launch reads through memory and through ``read(_:)`` and
/// ``readRecent(limit:maxTotalBytes:)``, which run what is pending first, and the quit runs it too
/// (``AgentPaneStateFiles/drained()``): only a crash loses the last window. A removal (a forgotten
/// chat) is written at once.
public nonisolated final class AgentPaneTailDisk: Sendable {
    public let directory: URL
    private let queue: DispatchQueue
    /// Keeps the newest save per file for one coalescing window, then writes on ``queue``.
    private let writer: CoalescingFileWriter
    private let limitFiles: Int
    private let limitBytes: Int
    private let limitTotal: Int
    /// Most files one folder keeps, so a trim's listing stays small whatever the chats weigh.
    public static let files = 500
    /// Most bytes one folder's files add up to: twenty full files, the bound when it was by count.
    public static let totalBytes = 20 * AgentPaneTailCache.bytes
    /// How long a save waits for a newer one of its file before it is written.
    public static let persistWindow: TimeInterval = 60
    /// Whether a file read back is one this keeps (a tail, by default); one that is not is removed.
    private let accepts: @Sendable (JSONValue) -> Bool
    /// Told each time a ``read(_:)`` is queued, before it runs (a test holds the queue there).
    private let readQueued: @Sendable () -> Void
    /// In-memory file-size bookkeeping on ``queue`` so writes well within ``limitFiles`` and
    /// ``limitTotal`` skip full `contentsOfDirectory` (`getattrlistbulk`) scans.
    private struct TrimBookkeeping: Sendable {
        var seeded = false
        var sizes: [String: Int] = [:]
        var totalBytes = 0
        var scanCount = 0
        var lastWrittenBytes = 0
    }
    private let trimBookkeeping = Mutex(TrimBookkeeping())
    /// Diagnostic counter for tests verifying that under-budget writes skip redundant directory scans.
    var trimScanCount: Int { trimBookkeeping.withLock { $0.scanCount } }

    /// - Parameters:
    ///   - accepts: Whether a value read back is one this keeps: a chat tail when nil; the chats'
    ///     drawn copies (``AgentPaneChatSnapshots``) keep theirs in a disk of their own.
    ///   - qos: The queue's class: utility for tails, user-initiated for a copy the next document
    ///     waits on before its first frame.
    public init(directory: URL, files: Int = AgentPaneTailDisk.files, bytes: Int = AgentPaneTailCache.bytes,
                totalBytes: Int = AgentPaneTailDisk.totalBytes,
                qos: DispatchQoS = .utility,
                accepts: (@Sendable (JSONValue) -> Bool)? = nil,
                readQueued: @escaping @Sendable () -> Void = {}) {
        self.directory = directory
        limitFiles = files
        limitBytes = bytes
        limitTotal = totalBytes
        self.accepts = accepts ?? { AgentPaneTailCache.holds($0) }
        self.readQueued = readQueued
        let queue = DispatchQueue(label: "com.cmuxterm.app.next.agent-pane.tail-disk", qos: qos)
        self.queue = queue
        writer = CoalescingFileWriter(queue: queue, window: Self.persistWindow)
    }

    /// The file chat `sessionId`'s tail is kept in.
    func url(for sessionId: String) -> URL {
        let digest = HexEncoding.lowercase(SHA256.hash(data: Data(sessionId.utf8)))
        return directory.appending(path: "\(digest).json")
    }

    /// Saves `tail` for `sessionId` off the main thread; nil removes its file.
    public func write(_ tail: JSONValue?, for sessionId: String) {
        let file = url(for: sessionId)
        let name = file.lastPathComponent
        guard let tail else {
            // A forgotten chat's copy goes now: a crash in the window must not bring it back.
            writer.save(to: file) { [self] in
                removeFromBookkeeping(name)
                return nil
            }
            writer.flushNow()
            return
        }
        let limitBytes = limitBytes, directory = directory
        writer.save(to: file, then: { [self] in
            let bytes = trimBookkeeping.withLock { $0.lastWrittenBytes }
            trimIfNeeded(afterWriting: name, bytes: bytes)
        }) { [self] in
            guard tail.fitsCompactUTF8(maxBytes: limitBytes) else {
                removeFromBookkeeping(name)
                return nil
            }
            let data = tail.utf8JSONData(sortedKeys: true)
            guard data.count <= limitBytes else {
                removeFromBookkeeping(name)
                return nil
            }
            trimBookkeeping.withLock { $0.lastWrittenBytes = data.count }
            try? FileManager.checked.createDirectory(at: directory, withIntermediateDirectories: true)
            return data
        }
    }

    /// The tail kept for `sessionId` once the saves queued before this call have run; nil when
    /// there is none, or the file is over the bound or is no tail.
    public func read(_ sessionId: String) async -> JSONValue? {
        let file = url(for: sessionId)
        let limit = limitBytes
        let accepts = accepts
        writer.flushNow()
        return await withCheckedContinuation { (done: CheckedContinuation<JSONValue?, Never>) in
            queue.async {
                done.resume(returning: Self.load(file, limit: limit, accepts: accepts))
            }
            readQueued()
        }
    }

    /// Loads up to `limit` newest valid tails from disk (bounded by `maxTotalBytes` combined) off
    /// the main thread, oldest first so the caller can insert them in recency order.
    public func readRecent(limit: Int, maxTotalBytes: Int = 6 * 1024 * 1024) async -> [(sessionId: String, tail: JSONValue)] {
        guard limit > 0, maxTotalBytes > 0 else { return [] }
        let directory = directory
        let limitBytes = limitBytes
        let accepts = accepts
        writer.flushNow()
        return await withCheckedContinuation { (done: CheckedContinuation<[(sessionId: String, tail: JSONValue)], Never>) in
            queue.async {
                let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
                guard let files = try? FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
                else {
                    done.resume(returning: [])
                    return
                }
                let dated = files
                    .filter { $0.pathExtension == "json" }
                    .map { file -> (URL, Date, Int) in
                        let values = try? file.blockingResourceValues(forKeys: keys)
                        return (file, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
                    }
                    .sorted(by: { $0.1 > $1.1 })
                var loaded: [(sessionId: String, tail: JSONValue)] = []
                var total = 0
                for (file, _, size) in dated {
                    guard loaded.count < limit else { break }
                    if size <= 0 || size > limitBytes || (total + size > maxTotalBytes && !loaded.isEmpty) { continue }
                    guard let tail = Self.load(file, limit: limitBytes, accepts: accepts),
                          let sessionId = Self.sessionId(of: tail),
                          !sessionId.isEmpty,
                          Self.filename(for: sessionId) == file.lastPathComponent
                    else { continue }
                    loaded.append((sessionId, tail))
                    total += size
                }
                done.resume(returning: loaded.reversed())
            }
        }
    }

    private static func filename(for sessionId: String) -> String {
        let digest = HexEncoding.lowercase(SHA256.hash(data: Data(sessionId.utf8)))
        return "\(digest).json"
    }

    private static func sessionId(of tail: JSONValue) -> String? {
        if let id = tail["summary"]?["sessionId"]?.stringValue, !id.isEmpty { return id }
        if let id = tail["events"]?.arrayValue?.first?["sessionId"]?.stringValue, !id.isEmpty { return id }
        return nil
    }

    /// Removes every kept tail, after the saves queued before this call.
    public func clear() {
        writer.discardPending()
        queue.async { [self, directory] in
            try? FileManager.checked.removeItem(at: directory)
            trimBookkeeping.withLock { state in
                state.seeded = false
                state.sizes.removeAll(keepingCapacity: true)
                state.totalBytes = 0
            }
        }
    }

    /// Whether a save is queued and has not run yet (the quit deadline's record names the folder).
    public var isSaving: Bool { writer.isBusy }

    /// Returns, holding no thread, once the work queued before this call has run.
    public func settled() async {
        await writer.settled()
    }

    /// Runs `work` on the queue after the work queued before it (a test holds the queue with it).
    func afterQueued(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    private static func load(_ file: URL, limit: Int, accepts: (JSONValue) -> Bool) -> JSONValue? {
        let size = (try? file.blockingResourceValues(forKeys: [.fileSizeKey]))?.fileSize
        guard let size else { return nil }
        guard size <= limit, let data = try? Data(blockingContentsOf: file),
              let tail = try? JSONValue.parse(data), accepts(tail)
        else {
            try? FileManager.checked.removeItem(at: file)
            return nil
        }
        return tail
    }

    private func removeFromBookkeeping(_ name: String) {
        trimBookkeeping.withLock { state in
            if let old = state.sizes.removeValue(forKey: name) {
                state.totalBytes = max(0, state.totalBytes - old)
            }
        }
    }

    /// Updates in-memory byte accounting on ``queue`` and skips scanning the directory when
    /// already seeded and within both ``limitFiles`` and ``limitTotal`` (or holding at most one file).
    private func trimIfNeeded(afterWriting name: String, bytes: Int) {
        let needsScan = trimBookkeeping.withLock { state -> Bool in
            guard state.seeded else { return true }
            let previous = state.sizes.updateValue(bytes, forKey: name) ?? 0
            state.totalBytes = max(0, state.totalBytes - previous) + bytes
            return state.sizes.count > 1 && (state.sizes.count > limitFiles || state.totalBytes > limitTotal)
        }
        if needsScan { trim() }
    }

    /// Walks the files newest first, keeping each while under ``limitFiles`` and it fits in ``limitTotal``;
    /// one that does not is removed and the walk goes on. The newest is always kept. On the queue only.
    private func trim() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        else { return }
        let dated = files.map { file in
            let values = try? file.blockingResourceValues(forKeys: keys)
            return (file, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
        }
        var kept = 0
        var total = 0
        var keptSizes: [String: Int] = [:]
        keptSizes.reserveCapacity(min(dated.count, max(0, limitFiles)))
        for (file, _, size) in dated.sorted(by: { $0.1 > $1.1 }) {
            if kept == 0 || (kept < limitFiles && total + size <= limitTotal) {
                kept += 1
                total += size
                keptSizes[file.lastPathComponent] = size
            } else {
                try? FileManager.checked.removeItem(at: file)
            }
        }
        trimBookkeeping.withLock { state in
            state.seeded = true
            state.sizes = keptSizes
            state.totalBytes = total
            state.scanCount += 1
        }
    }
}

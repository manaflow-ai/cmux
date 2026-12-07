import CmuxNextCompat
public import CmuxNextSettings
import CryptoKit
public import Foundation

/// The disk tier under ``AgentPaneTailCache``: each chat's kept tail as one small JSON file, so a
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
/// Bounded by bytes, not by a count of chats: the newest files whose sizes add up to at most
/// ``totalBytes`` (20 MiB, the old worst case of twenty full files), and at most ``files`` of them,
/// each at most ``AgentPaneTailCache/bytes``; the least recently written go first. Twenty files
/// kept the twenty chats written last, and a big chat that streams writes every few seconds, so a
/// quiet small chat fell out and opened cold after a restart while the big one drew at once (Leo,
/// 2026-11-13: "why cant small ones be faster too?"). By bytes, a small chat costs what it holds.
/// A file over the bound, or one that does not decode as a tail, is removed and read as none.
/// File names are a hash of the session id, so no id names a path. ``clear()`` (sign-out) removes
/// the whole folder. The app has one per folder, from ``AgentPaneStateFiles/tails(in:)``, so the
/// quit awaits its queued saves with the other state files' (#36492 review F3).
public nonisolated final class AgentPaneTailDisk: Sendable {
    public let directory: URL
    private let queue: DispatchQueue
    /// Keeps the newest save per file for one coalescing window, then writes on ``queue``.
    private let writer: CoalescingFileWriter
    private let limitBytes: Int
    private let retention: Retention

    /// Most files one folder keeps, so a trim's listing stays small whatever the chats weigh.
    public static let files = 500
    /// Most bytes one folder's files add up to: twenty full files, the bound when it was by count.
    public static let totalBytes = 20 * AgentPaneTailCache.bytes
    /// Whether a file read back is one this keeps (a tail, by default); one that is not is removed.
    private let accepts: @Sendable (JSONValue) -> Bool
    /// Told each time a ``read(_:)`` is queued, before it runs (a test holds the queue there).
    private let readQueued: @Sendable () -> Void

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
        limitBytes = bytes
        let retention = Retention(directory: directory, files: files, bytes: totalBytes)
        self.retention = retention
        self.accepts = accepts ?? { AgentPaneTailCache.holds($0) }
        self.readQueued = readQueued
        let queue = DispatchQueue(label: "com.cmuxterm.app.next.agent-pane.tail-disk", qos: qos)
        self.queue = queue
        writer = CoalescingFileWriter(
            queue: queue, window: qos == .utility ? CoalescingFileWriter.defaultWindow : 0.02,
            onDrained: { retention.didDrain() }
        )
    }

    /// The file chat `sessionId`'s tail is kept in.
    func url(for sessionId: String) -> URL {
        let digest = SHA256.hash(data: Data(sessionId.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(digest).json")
    }

    /// Saves `tail` for `sessionId` off the main thread; nil removes its file.
    public func write(_ tail: JSONValue?, for sessionId: String) {
        let file = url(for: sessionId)
        guard let tail else {
            writer.save(to: file) { nil }
            return
        }
        let limitBytes = limitBytes, directory = directory
        writer.save(to: file, then: { [retention] in retention.didWrite(file) }) {
            var text = ""
            tail.appendCompactText(to: &text)
            let data = Data(text.utf8)
            guard data.count <= limitBytes else { return nil }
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
        let digest = SHA256.hash(data: Data(sessionId.utf8)).map { String(format: "%02x", $0) }.joined()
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
        queue.async { [directory] in try? FileManager.checked.removeItem(at: directory) }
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
              let tail = try? JSONDecoder().decode(JSONValue.self, from: data), accepts(tail)
        else {
            try? FileManager.checked.removeItem(at: file)
            return nil
        }
        return tail
    }

    /// Keeps the newest files that fit the caps. All disk access here runs on the writer's queue.
    private final class Retention: Sendable {
        private struct Usage: Sendable {
            var sizes: [String: Int] = [:]
            var bytes = 0

            mutating func record(_ file: URL, size: Int) {
                bytes += size - (sizes.updateValue(size, forKey: file.lastPathComponent) ?? 0)
            }
        }

        private struct Batch: Sendable {
            var usage: Usage?
            var skippedScan = false
        }

        private let directory: URL
        private let limitFiles: Int
        private let limitBytes: Int
        private let batch = Mutex(Batch())

        init(directory: URL, files: Int, bytes: Int) {
            self.directory = directory
            limitFiles = files
            limitBytes = bytes
        }

        func didWrite(_ file: URL) {
            if let size = (try? file.blockingResourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                let fits = batch.withLock { batch in
                    guard batch.usage != nil else { return false }
                    batch.usage?.record(file, size: size)
                    let fits = batch.usage.map { $0.sizes.count <= limitFiles && $0.bytes <= limitBytes } ?? false
                    if fits { batch.skippedScan = true }
                    return fits
                }
                if fits { return }
            }
            let usage = scanAndTrim()
            batch.withLock { $0 = Batch(usage: usage) }
        }

        func didDrain() {
            let skippedScan = batch.withLock { batch in
                let skipped = batch.skippedScan
                batch = Batch()
                return skipped
            }
            // Same-profile app processes can overlap at relaunch. Recheck the live folder
            // once after a batch that used its local sizes before releasing queued reads.
            if skippedScan { _ = scanAndTrim() }
        }

        private func scanAndTrim() -> Usage? {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
            guard let files = try? FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            else { return nil }
            let dated = files.map { file in
                let values = try? file.blockingResourceValues(forKeys: keys)
                return (file, values?.contentModificationDate ?? .distantPast, values?.fileSize)
            }
            var usage = Usage()
            var reliable = true
            for (file, _, measuredSize) in dated.sorted(by: { $0.1 > $1.1 }) {
                let size = measuredSize ?? 0
                if usage.sizes.isEmpty || (usage.sizes.count < limitFiles && usage.bytes + size <= limitBytes) {
                    usage.record(file, size: size)
                    if measuredSize == nil { reliable = false }
                } else {
                    do { try FileManager.checked.removeItem(at: file) }
                    catch { reliable = false }
                }
            }
            return reliable ? usage : nil
        }
    }
}

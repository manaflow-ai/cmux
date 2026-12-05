import CoreServices
import Foundation

/// Whether anything under a folder changed after an FSEvents clock reading, from the volume's event history: a Cloud
/// compose's prep copies the folder while the person types, and the Send takes that copy only when nothing under the
/// folder changed since the copy began (``CloudComposePrepLedger``); otherwise the Send copies the folder as it is now.
/// Changes inside `.git` and Finder's `.DS_Store` do not count: the copy is of the working files. Anything the history
/// cannot answer (a folder off a local APFS or HFS+ volume, which may keep no history, dropped events, the folder itself
/// moved or replaced, no answer in time) counts as a change. After the history ends,
/// the query listens `grace` longer: a change made just before the ask may reach the stream live rather than in the history.
public enum CloudFolderChanges {
    /// The FSEvents clock now, read before a copy starts: a change during the copy counts as after it.
    public static func now() -> UInt64 { FSEventsGetCurrentEventId() }

    /// Whether anything under `folder` changed after `since` (``now()``); true when the history does not say within `limit`.
    /// Off the caller's actor: `realpath` and `statfs` may wait on a slow volume.
    @concurrent public static func changed(_ folder: String, since: UInt64, grace: Duration = .milliseconds(150), limit: Duration = .seconds(1)) async -> Bool {
        let root = real(folder)
        guard historyKept(root) else { return true }
        let query = CloudFolderChangesQuery(folder: root)
        return await withCheckedContinuation { continuation in
            query.run(since: since, grace: grace, limit: limit) { continuation.resume(returning: $0) }
        }
    }

    /// Whether `path` is on a local APFS or HFS+ volume, whose FSEvents history a query can replay.
    static func historyKept(_ path: String) -> Bool {
        var info = statfs()
        guard statfs(path, &info) == 0, info.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        let type = withUnsafeBytes(of: info.f_fstypename) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
        return type == "apfs" || type == "hfs"
    }

    /// `path` with its symlinks resolved (FSEvents reports real paths: `/private/var`, not `/var`).
    static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whether an event at `path` counts as a change of the copied files under `folder`.
    static func counts(_ path: String, folder: String) -> Bool {
        let root = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        let inner = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
        let parts = inner.split(separator: "/")
        return !parts.contains(".git") && parts.last != ".DS_Store"
    }
}

/// One history query: an FSEventStream from `since` that answers once, at the history's end, at the first change, or
/// at its time limit.
// FSEvents has no async API; the stream is created, called back and stopped on `queue`, so every mutation happens there.
final class CloudFolderChangesQuery: @unchecked Sendable { // crash-allow: `stream` and `answer` change only on the serial `queue` (run, the FSEvents callback, finish); `folder` is immutable
    private let folder: String
    private let queue = DispatchQueue(label: "cmux.cloud.folder-changes", qos: .userInitiated)
    private var stream: FSEventStreamRef?
    private var answer: (@Sendable (Bool) -> Void)?
    private var grace: Double = 0

    init(folder: String) {
        self.folder = folder
    }

    func run(since: UInt64, grace: Duration, limit: Duration, answer: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            self.answer = answer
            self.grace = Self.seconds(grace)
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                               retain: nil, release: nil, copyDescription: nil)
            // WatchRoot: the folder itself moved or replaced comes as RootChanged (a change).
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagWatchRoot)
            guard let created = FSEventStreamCreate(nil, cloudFolderChangesCallback, &context, [folder] as CFArray,
                                                    FSEventStreamEventId(since), 0, flags) else { return finish(true) }
            stream = created
            // Keeps self alive while the stream may call back; released in finish().
            _ = Unmanaged.passRetained(self)
            FSEventStreamSetDispatchQueue(created, queue)
            guard FSEventStreamStart(created) else { return finish(true) }
            queue.asyncAfter(deadline: .now() + Self.seconds(limit)) { [self] in finish(true) }
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    func deliver(paths: [String], flags: [FSEventStreamEventFlags]) {
        let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped)
        for (path, flag) in zip(paths, flags) {
            if flag & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 {
                queue.asyncAfter(deadline: .now() + grace) { [self] in finish(false) }
                continue
            }
            if flag & lost != 0 || CloudFolderChanges.counts(path, folder: folder) { return finish(true) }
        }
    }

    private func finish(_ changed: Bool) {
        guard let answer else { return }
        self.answer = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            Unmanaged.passUnretained(self).release()
        }
        answer(changed)
    }
}

private func cloudFolderChangesCallback(
    _ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
    _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
    _ ids: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    let query = Unmanaged<CloudFolderChangesQuery>.fromOpaque(info).takeUnretainedValue()
    let list = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String]) ?? []
    query.deliver(paths: list, flags: Array(UnsafeBufferPointer(start: flags, count: count)))
}

public import CmuxNextCompat
public import Foundation
import CmuxNextWakeups
import os

/// acpmux's machine consent, one per OS user and shared by every shipped build:
/// `<the user's home>/.acpmux/machine-consent/{enrolled.json,consent.json,refusal.json}`; a DEV build has its
/// own in its acpmux home (acpmux `machine_consent.rs own_root`). A change there
/// (the folder made at the first join, a file made, replaced, rewritten or removed) is one element, so the
/// app asks acpmux again (`machine_consent_get`); the files are never read for a decision. Event-driven:
/// the folder through ``FolderChanges`` (through a parent until it exists) and each file through its own
/// vnode watch, armed again after each folder change. Both are armed in ``events(armed:)`` itself, before
/// it returns and before its watch loop starts (``FolderChanges/events()`` returns once it is registered, on the folder or
/// its nearest existing parent): the folder's first, then the files', then `armed` runs, then the stream
/// yields once. So a change made from then on (the folder made, a file written) is seen by a watch, and
/// one made while they armed is read by that first ask. Ends when the consumer stops iterating.
public nonisolated struct MachineConsentChanges: Sendable {
    public static let files = ["enrolled.json", "consent.json", "refusal.json"]

    public let folder: URL
    /// The files watched in it (``files`` by default; the read grant card watches `read-grants.json`).
    public let names: [String]

    public init(folder: URL, files: [String] = MachineConsentChanges.files) {
        self.folder = folder
        names = files
    }

    /// - Parameter armed: Runs once both watches are armed, before the first element and before the watch
    ///   loop starts (the handshake a caller can make a change in).
    public func events(armed: () -> Void = {}) async -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let folder = folder, names = names
        // Armed here, in this order: the folder (FolderChanges arms in events(), not in its loop), then the
        // files, then one element, so nothing made or replaced while they armed is missed.
        let folderChanges = await FolderChanges(folders: [folder]).events()
        let state = OSAllocatedUnfairLock(initialState: Self.snapshot(names, in: folder))
        let first = Self.watchFiles(names, in: folder, state: state, continuation)
        armed()
        continuation.yield()
        // task-owner: the stream's watch loop; cancelled when the consumer stops iterating
        let loop = Task.detached(priority: .utility) {
            var watches = first
            // wakeup-allow: each pass waits for one file-system event in the consent folder, never polls
            for await _ in folderChanges {
                watches.forEach { $0.cancel() }
                watches = Self.watchFiles(names, in: folder, state: state, continuation)
                let next = Self.snapshot(names, in: folder)
                let changed = state.withLock { current -> Bool in
                    guard current != next else { return false }
                    current = next
                    return true
                }
                if changed { continuation.yield() }
            }
            watches.forEach { $0.cancel() }
            continuation.finish()
        }
        continuation.onTermination = { _ in loop.cancel() }
        return stream
    }

    /// Metadata-only fingerprint of the folder (existence/inode) and watched files (`lstat` only;
    /// file contents are never read). Prevents unrelated writes in the consent folder (e.g.
    /// `refusal.json` when watching `read-grants.json`) from triggering spurious daemon reads.
    private struct FileFingerprint: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct Snapshot: Equatable, Sendable {
        let folderInode: ino_t?
        let files: [String: FileFingerprint]
    }

    private static func snapshot(_ files: [String], in folder: URL) -> Snapshot {
        var dirStat = stat()
        let folderInode: ino_t? = lstat(folder.path, &dirStat) == 0 ? dirStat.st_ino : nil
        var entries: [String: FileFingerprint] = [:]
        if folderInode != nil {
            for name in files {
                var st = stat()
                if lstat(folder.appending(path: name).path, &st) == 0 {
                    entries[name] = FileFingerprint(
                        dev: st.st_dev, ino: st.st_ino, size: st.st_size,
                        mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec
                    )
                }
            }
        }
        return Snapshot(folderInode: folderInode, files: entries)
    }

    /// A watch on each consent file that exists now: a write in place, a replace or a removal yields.
    private static func watchFiles(_ files: [String], in folder: URL,
                                   state: OSAllocatedUnfairLock<Snapshot>,
                                   _ continuation: AsyncStream<Void>.Continuation) -> [any DispatchSourceFileSystemObject] {
        files.compactMap { name in
            let fd = open(folder.appending(path: name).path, O_EVTONLY)
            guard fd >= 0 else { return nil }
            // DispatchSource for file watching: no Foundation async equivalent (idle-wakeups.md).
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete, .attrib],
                                                                   queue: .global(qos: .utility))
            source.setEventHandler {
                let next = Self.snapshot(files, in: folder)
                state.withLock { $0 = next }
                continuation.yield()
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            return source
        }
    }
}

extension MachineConsentChanges {
    /// acpmux's consent folder, from the user's password entry (`getpwuid`), never `HOME` or `ACPMUX_HOME`.
    public static var folder: URL? { folder(of: BuildStatePaths.current.build) }

    static func folder(of build: BuildIdentity) -> URL? {
        guard let home = getpwuid(geteuid())?.pointee.pw_dir else { return nil }
        let account = URL(fileURLWithPath: String(cString: home), isDirectory: true)
        let own = false
        let acpmux = own ? build.acpmuxHome(userHome: account) : account.appending(path: ".acpmux", directoryHint: .isDirectory)
        return acpmux.appending(path: "machine-consent", directoryHint: .isDirectory)
    }
}

import Foundation
#if canImport(os)
import os
#endif

/// This run's folder for the rows on disk, in Caches; the folders earlier runs left are deleted.
public enum WorkspaceRowFolder {
    private static let run = UUID().uuidString
    private static let purged = OSAllocatedUnfairLock(initialState: false)

    private static var root: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return caches.appending(path: "WorkspaceRows", directoryHint: .isDirectory)
    }

    public static var current: URL { root.appending(path: run, directoryHint: .isDirectory) }

    /// Deletes the files earlier runs of the app left (one that was killed never deleted its own),
    /// once a run, off the caller's thread: as the first Mac's line is made, whether or not this
    /// run ever writes a file.
    public static func purgeEarlierRuns() {
        let first = purged.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard first else { return }
        let root = root, current = run
        DispatchQueue.global(qos: .utility).async {
            let runs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for run in runs where run.lastPathComponent != current { try? FileManager.default.removeItem(at: run) }
        }
    }
}

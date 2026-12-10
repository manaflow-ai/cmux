import CmuxNextCompat
package import Foundation

/// A tab's working folder (#16620). New Browser Tab never takes an address from
/// the selected tab: it opens blank (#37384).
package struct WorkingURL {
    package init() {}

    /// An agent's cwd comes from its page: use it only as an absolute path
    /// to a directory on this Mac (a remote agent's folder is not one).
    /// Touches the disk: off the main actor (``isDirectoryOffMain(_:)``), or remembered
    /// (``AcpmuxPaneSessions/directories``); 668 ms on a loaded Mac's main thread (#79699), so the detector records a
    /// main-thread call.
    package nonisolated static func isDirectory(_ path: String, fileManager: FileManager = .default) -> Bool {
        guard path.hasPrefix("/") else { return false }
        return blockingCall(.fileIO) {
            var directory: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
        }
    }

    /// ``isDirectory(_:fileManager:)`` read off the main actor.
    @concurrent package static func isDirectoryOffMain(_ path: String) async -> Bool {
        isDirectory(path)
    }
}

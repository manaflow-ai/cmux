import CmuxNextCompat
package import Foundation

/// A tab's working folder (#16620). New Browser Tab never takes an address from
/// the selected tab: it opens blank (#37384).
package struct WorkingURL {
    package init() {}

    /// An agent's cwd comes from its page: use it only as an absolute path
    /// to a directory on this Mac (a remote agent's folder is not one). Reads the disk: off the main
    /// thread (``isDirectoryOffMain(_:)``), or ``lastKnownDirectory(_:)`` on it.
    package static func isDirectory(_ path: String, fileManager: FileManager = .default) -> Bool {
        // A seam of the main-thread blocking detector: this stat held the main thread for 0.7 to 6.8 s under load
        // (https://github.com/manaflow-ai/cmux/issues/79960).
        assertBlockingAllowed(.fileIO)
        var directory: ObjCBool = false
        let answer = path.hasPrefix("/") && fileManager.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
        if path.hasPrefix("/") { FolderPresence.note(path, answer) }
        return answer
    }

    /// ``isDirectory(_:fileManager:)`` read off the main actor.
    package static func isDirectoryOffMain(_ path: String) async -> Bool {
        await Task.detached(priority: .userInitiated) { isDirectory(path) }.value
    }

    /// For the main actor, which never waits on the disk: the last answer ``isDirectory(_:fileManager:)``
    /// gave for `path`, and a fresh read started off the main thread for the next ask. An absolute path
    /// never read yet counts as a folder: the folders asked about (a chat's session folder acpmux
    /// checked, a Choose Folder… pick, a start folder) exist but for a race, and a terminal's own
    /// folder already reaches the daemon unread, which starts a missing one in its default folder.
    package static func lastKnownDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let known = FolderPresence.lastAnswer(path)
        FolderPresence.refresh(path)
        return known ?? true
    }
}

/// ``WorkingURL``'s answers, kept for the main actor (``WorkingURL/lastKnownDirectory(_:)``). The lock is held
/// only for a dictionary read or write, never across the disk.
private enum FolderPresence {
    private struct State {
        var answers: [String: Bool] = [:]
        var reading: Set<String> = []
    }

    private static let state = Mutex(State())

    static func lastAnswer(_ path: String) -> Bool? { state.withLock { $0.answers[path] } }

    static func note(_ path: String, _ answer: Bool) {
        state.withLock { state in
            if state.answers.count >= 256, state.answers[path] == nil { state.answers.removeAll() }
            state.answers[path] = answer
        }
    }

    /// Reads `path` again off the main thread, once at a time per path.
    static func refresh(_ path: String) {
        guard state.withLock({ $0.reading.insert(path).inserted }) else { return }
        // task-owner: one stat of a folder the main actor asked about; its answer lands in the map, nothing waits for it
        Task.detached(priority: .utility) {
            _ = WorkingURL.isDirectory(path)
            state.withLock { _ = $0.reading.remove(path) }
        }
    }
}

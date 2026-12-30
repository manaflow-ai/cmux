import CmuxNextCompat
package import Foundation

/// A tab's working folder (#16620). New Browser Tab never takes an address from
/// the selected tab: it opens blank (#37384).
package struct WorkingURL {
    package init() {}

    /// An agent's cwd comes from its page: use it only as an absolute path
    /// to a directory on this Mac (a remote agent's folder is not one). Reads the disk: off the main
    /// thread (``isDirectoryOffMain(_:)``), or ``FolderPresence/lastKnownDirectory(_:)`` on it.
    nonisolated package static func isDirectory(_ path: String, fileManager: FileManager = .default) -> Bool {
        // A seam of the main-thread blocking detector: this stat held the main thread for 0.7 to 6.8 s under load
        // (https://github.com/manaflow-ai/cmux/issues/79960).
        assertBlockingAllowed(.fileIO)
        var directory: ObjCBool = false
        return path.hasPrefix("/") && fileManager.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    /// ``isDirectory(_:fileManager:)`` read off the main actor.
    nonisolated package static func isDirectoryOffMain(_ path: String) async -> Bool {
        await Task.detached(priority: .userInitiated) { isDirectory(path) }.value
    }
}

/// Whether local folders exist, as last read off the main thread, for the main actor, which never waits on
/// the disk (https://github.com/manaflow-ai/cmux/issues/79960). The agent tab store owns one. The lock is held
/// only for a dictionary read or write, never across the disk.
nonisolated package final class FolderPresence: Sendable {
    private struct State {
        var answers: [String: Bool] = [:]
        var order: [String] = []
        var orderHead = 0
        var reading: Set<String> = []
    }

    private let state = Mutex(State())
    private let maxEntries: Int

    package init(maxEntries: Int = 256) {
        self.maxEntries = max(1, maxEntries)
    }

    var cachedCount: Int { state.withLock { $0.answers.count } }

    func cachedAnswer(for path: String) -> Bool? { state.withLock { $0.answers[path] } }

    /// The last answer ``WorkingURL/isDirectory(_:fileManager:)`` gave here for `path`, and a fresh read started
    /// off the main thread for the next ask. An absolute path never read yet counts as a folder: the folders
    /// asked about (a chat's session folder acpmux checked, a Choose Folder… pick, a start folder) exist but
    /// for a race, and a terminal's own folder already reaches the daemon unread, which starts a missing one in
    /// its default folder.
    package func lastKnownDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let known = state.withLock { $0.answers[path] }
        refresh(path)
        return known ?? true
    }

    /// Reads `path` off the main thread and keeps the answer.
    nonisolated package func isDirectoryOffMain(_ path: String) async -> Bool {
        let answer = await WorkingURL.isDirectoryOffMain(path)
        note(path, answer)
        return answer
    }

    nonisolated func note(_ path: String, _ answer: Bool) {
        state.withLock { state in
            if state.answers[path] != nil {
                state.answers[path] = answer
                return
            }
            while state.answers.count >= maxEntries, state.orderHead < state.order.count {
                let evicted = state.order[state.orderHead]
                state.orderHead += 1
                state.answers.removeValue(forKey: evicted)
            }
            if state.orderHead >= 64, state.orderHead * 2 >= state.order.count {
                state.order.removeFirst(state.orderHead)
                state.orderHead = 0
            }
            state.answers[path] = answer
            state.order.append(path)
        }
    }

    /// Reads `path` again off the main thread, once at a time per path.
    nonisolated private func refresh(_ path: String) {
        guard state.withLock({ $0.reading.insert(path).inserted }) else { return }
        // task-owner: one stat of a folder the main actor asked about; its answer lands in the map, nothing waits for it
        Task.detached(priority: .utility) { [self] in
            note(path, WorkingURL.isDirectory(path))
            state.withLock { _ = $0.reading.remove(path) }
        }
    }
}

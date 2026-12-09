import CmuxNextCompat
public import Foundation

/// Saved copies of the chat patches diff tabs show (``DiffChatPatch``), so such a tab shows its
/// patch again after a relaunch or Reopen Closed (#76283): the patch lives only in the app's
/// memory, and the tab's route (``DiffTabRoute/chatPatch(title:saved:)``) names its copy here.
/// One file per patch in `diff-chat-patches/` beside the recents; at most ``limit`` bytes each.
/// A copy stays after its tab closes (Reopen Closed brings the tab back) and goes when it is
/// older than ``keep``, swept on the first save of a launch. Reads and writes run off the main actor.
public nonisolated final class DiffChatPatchStore: Sendable {
    public static let folderName = "diff-chat-patches"
    /// A larger patch is not kept: its tab comes back saying so.
    static let limit = 4 * 1024 * 1024
    static let keep: TimeInterval = 14 * 24 * 60 * 60

    public let folder: URL
    private let swept = Mutex(false)
    /// The last write; each waits for the one before it, so a tab's newer patch lands last.
    private let last = Mutex<Task<Void, Never>?>(nil)

    public init(folder: URL) {
        self.folder = folder
    }

    /// The store beside the recents file at `recents`.
    public static func standardURL(recents: URL) -> URL {
        recents.deletingLastPathComponent().appending(path: folderName, directoryHint: .isDirectory)
    }

    /// Whether `id` is a saved copy's id (a UUID, never a path).
    public static func isID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil
    }

    /// Saves `patch` as `id` after every earlier write (``save(_:as:)``), not waiting for it.
    public func enqueue(_ patch: DiffChatPatch, as id: String) {
        last.withLock { last in
            let previous = last
            // task-owner: one ordered write of a tab's saved patch; ``flushed()`` waits for it
            last = Task {
                await previous?.value
                await self.save(patch, as: id)
            }
        }
    }

    /// Waits for every write ``enqueue(_:as:)`` started.
    public func flushed() async {
        await last.withLock { $0 }?.value
    }

    /// Saves `patch` as `id` (a new UUID the tab's route names before the write ends), replacing
    /// an earlier copy; false when it is too large (an earlier copy is removed) or the write failed.
    @discardableResult
    @concurrent public func save(_ patch: DiffChatPatch, as id: String) async -> Bool {
        guard Self.isID(id) else { return false }
        guard patch.text.utf8.count <= Self.limit else {
            try? FileManager.checked.removeItem(at: url(id))
            return false
        }
        let first = swept.withLock { swept -> Bool in
            defer { swept = true }
            return !swept
        }
        if first { sweep() }
        let saved = Saved(text: patch.text, file: patch.file, title: patch.title)
        do {
            try FileManager.checked.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).blockingWrite(to: url(id), options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    /// The patch saved as `id`; nil when it is gone or unreadable.
    @concurrent public func load(_ id: String) async -> DiffChatPatch? {
        guard Self.isID(id), let data = try? Data(blockingContentsOf: url(id)),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        return DiffChatPatch(text: saved.text, file: saved.file, title: saved.title)
    }

    private func url(_ id: String) -> URL {
        folder.appending(path: id.lowercased() + ".json", directoryHint: .notDirectory)
    }

    private func sweep() {
        let manager = FileManager.checked
        guard let names = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-Self.keep)
        for file in names where file.pathExtension == "json" {
            let modified = (try? file.blockingResourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff { try? manager.removeItem(at: file) }
        }
    }

    private struct Saved: Codable {
        var text: String
        var file: String?
        var title: String
    }
}

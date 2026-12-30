import CmuxNextCompat
import Darwin
import Foundation

/// File-identity cache and in-flight coalescer for `acpmux --version` build probes.
///
/// Keyed by POSIX file identity `(path, dev, ino, size, mtime)` via `stat(2)` so replacing the
/// bundled binary in place (Sparkle update or symlink target swap) invalidates automatically.
/// Transient failures (`nil`) are never cached.
nonisolated final class AcpmuxBundledBuildCache: Sendable {
    struct FileKey: Hashable, Sendable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct State: Sendable {
        var cached: [FileKey: String] = [:]
        var inbox: [FileKey] = []
        var outbox: [FileKey] = []
        var inFlight: [FileKey: Task<String?, Never>] = [:]

        mutating func store(_ build: String, for key: FileKey, maxEntries: Int) {
            if cached[key] != nil {
                cached[key] = build
                return
            }
            while cached.count >= maxEntries {
                if outbox.isEmpty {
                    guard !inbox.isEmpty else { break }
                    outbox = inbox.reversed()
                    inbox.removeAll(keepingCapacity: true)
                }
                guard let evicted = outbox.popLast() else { break }
                cached.removeValue(forKey: evicted)
            }
            cached[key] = build
            inbox.append(key)
        }
    }

    private enum Lookup {
        case hit(String)
        case awaitTask(Task<String?, Never>)
    }

    private let state = Mutex(State())
    private let maxEntries: Int

    init(maxEntries: Int = 64) {
        self.maxEntries = max(1, maxEntries)
    }

    var cachedCount: Int { state.withLock { $0.cached.count } }

    func cachedValue(for key: FileKey) -> String? { state.withLock { $0.cached[key] } }

    func store(_ build: String, for key: FileKey) {
        state.withLock { $0.store(build, for: key, maxEntries: maxEntries) }
    }

    static func fileKey(for executable: URL) -> FileKey? {
        var st = stat()
        guard stat(executable.path, &st) == 0 else { return nil }
        return FileKey(
            path: executable.path,
            device: st.st_dev,
            inode: st.st_ino,
            size: st.st_size,
            mtimeSec: Int(st.st_mtimespec.tv_sec),
            mtimeNsec: Int(st.st_mtimespec.tv_nsec)
        )
    }

    @concurrent func resolve(_ executable: URL, probe: @escaping @Sendable () async -> String?) async -> String? {
        guard let key = Self.fileKey(for: executable) else { return await probe() }
        let lookup: Lookup = state.withLock { state in
            if let hit = state.cached[key] { return .hit(hit) }
            if let running = state.inFlight[key] { return .awaitTask(running) }
            // task-owner: one coalesced `acpmux --version` probe per file identity; finishes when the child exits
            let task = Task<String?, Never> { [self] in
                let build = await probe()
                self.state.withLock { state in
                    state.inFlight.removeValue(forKey: key)
                    if let build {
                        state.store(build, for: key, maxEntries: self.maxEntries)
                    }
                }
                return build
            }
            state.inFlight[key] = task
            return .awaitTask(task)
        }
        switch lookup {
        case .hit(let build): return build
        case .awaitTask(let task): return await task.value
        }
    }
}

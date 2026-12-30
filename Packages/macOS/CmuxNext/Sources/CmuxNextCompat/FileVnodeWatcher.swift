import Darwin
import Dispatch
public import Foundation

/// Watches one file for changes with kernel vnode events (no polling).
///
/// Follows in-place writes, atomic renames, and delete-and-recreate by watching
/// both the target file and its nearest existing ancestor directory.
public nonisolated final class FileVnodeWatcher: Sendable {
    private struct State {
        var fileSource: (any DispatchSourceFileSystemObject)?
        var directorySource: (any DispatchSourceFileSystemObject)?
        var watchedDirectory: URL?
        var fileIdentity: (dev: dev_t, ino: ino_t)?
        var isStopped = false
    }

    public let url: URL
    private let queue = DispatchQueue(label: "com.cmuxterm.next.file.vnode.watcher", qos: .utility)
    private let onChange: @Sendable () -> Void
    private let state = Mutex<State>(State())

    public init(url: URL, onChange: @escaping @Sendable () -> Void) {
        self.url = url
        self.onChange = onChange
    }

    deinit {
        state.withLock { current in
            current.fileSource?.cancel()
            current.directorySource?.cancel()
        }
    }

    /// Arms the watch and optionally reports an initial change event.
    public func start(reportInitialChange: Bool = true) {
        state.withLock { current in
            current.isStopped = false
            rearm(&current)
        }
        if reportInitialChange {
            queue.async { [weak self] in
                guard let self, !self.state.withLock({ $0.isStopped }) else { return }
                self.onChange()
            }
        }
    }

    public func stop() {
        state.withLock { current in
            current.isStopped = true
            current.fileSource?.cancel()
            current.fileSource = nil
            current.directorySource?.cancel()
            current.directorySource = nil
            current.watchedDirectory = nil
            current.fileIdentity = nil
        }
    }

    private func rearm(_ current: inout State) {
        guard !current.isStopped else { return }
        let target = url.resolvingSymlinksInPath()
        var directory = Self.nearestExistingDirectory(for: target.deletingLastPathComponent())
        while directory != current.watchedDirectory {
            current.directorySource?.cancel()
            current.directorySource = makeSource(path: directory.path, events: [.write, .delete, .rename, .link]) { [weak self] _ in
                self?.directoryChanged()
            }
            current.watchedDirectory = directory
            directory = Self.nearestExistingDirectory(for: target.deletingLastPathComponent())
        }
        let identity = Self.identity(of: target.path)
        let identityChanged = identity?.dev != current.fileIdentity?.dev || identity?.ino != current.fileIdentity?.ino
        if current.fileSource == nil || identityChanged {
            current.fileSource?.cancel()
            current.fileSource = identity == nil ? nil : makeSource(
                path: target.path,
                events: [.write, .extend, .delete, .rename, .attrib, .revoke]
            ) { [weak self] events in
                self?.fileChanged(events)
            }
            current.fileIdentity = identity
        }
    }

    private func directoryChanged() {
        let changed = state.withLock { current -> Bool in
            guard !current.isStopped else { return false }
            let before = current.fileIdentity
            rearm(&current)
            let after = current.fileIdentity
            return before?.dev != after?.dev || before?.ino != after?.ino
        }
        if changed { onChange() }
    }

    private func fileChanged(_ events: DispatchSource.FileSystemEvent) {
        let shouldNotify = state.withLock { current -> Bool in
            guard !current.isStopped else { return false }
            if !events.isDisjoint(with: [.delete, .rename, .revoke]) {
                current.fileSource?.cancel()
                current.fileSource = nil
                current.fileIdentity = nil
                rearm(&current)
            }
            return true
        }
        if shouldNotify { onChange() }
    }

    private func makeSource(
        path: String,
        events: DispatchSource.FileSystemEvent,
        handler: @escaping @Sendable (DispatchSource.FileSystemEvent) -> Void
    ) -> (any DispatchSourceFileSystemObject)? {
        let descriptor = open(path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: queue)
        source.setEventHandler { [weak source] in
            handler(source?.data ?? [])
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private static func nearestExistingDirectory(for directory: URL) -> URL {
        var candidate = directory
        while !isDirectory(candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        return candidate
    }

    private static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func identity(of path: String) -> (dev: dev_t, ino: ino_t)? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return (info.st_dev, info.st_ino)
    }
}

public import Foundation

/// Watches one file for changes with kernel vnode events (no polling).
///
/// Editors save in different ways: in place (write), atomic rename over the
/// file, or delete and recreate. The watcher observes the file itself and
/// its directory, and re-opens the file source whenever the directory
/// changes, so every save style reports a change. When the directory does
/// not exist yet it watches the nearest existing ancestor and moves down as
/// directories appear. `onChange` runs on a private serial queue; bursts of
/// events call it several times, so consumers should read the file's latest
/// state rather than count events.
public final class ConfigFileWatcher: Sendable {
    private struct State {
        var fileSource: (any DispatchSourceFileSystemObject)?
        var directorySource: (any DispatchSourceFileSystemObject)?
        var watchedDirectory: URL?
        var fileIdentity: (dev: dev_t, ino: ino_t)?
        var isStopped = false
    }

    public let url: URL
    private let queue = DispatchQueue(label: "com.cmuxterm.next.settings.watcher")
    private let onChange: @Sendable () -> Void
    private let state = Mutex(State())

    public init(url: URL, onChange: @escaping @Sendable () -> Void) {
        self.url = url
        self.onChange = onChange
    }

    deinit {
        state.withLock {
            $0.fileSource?.cancel()
            $0.directorySource?.cancel()
        }
    }

    /// Arms the watch, then optionally reports one change so the consumer
    /// reads the file after the watch exists. A consumer that already has a
    /// current snapshot can disable that initial notification and react only
    /// to subsequent edits.
    public func start() {
        start(reportInitialChange: true)
    }

    public func start(reportInitialChange: Bool = true) {
        // Arm before returning so a caller that just read a snapshot cannot
        // lose a save in the gap between that read and the watcher setup.
        queue.blockingSync { [self] in
            state.withLock { $0.isStopped = false }
            rearm()
            if reportInitialChange { onChange() }
        }
    }

    public func stop() {
        queue.blockingSync { [self] in
            state.withLock {
                $0.isStopped = true
                $0.fileSource?.cancel()
                $0.fileSource = nil
                $0.directorySource?.cancel()
                $0.directorySource = nil
                $0.watchedDirectory = nil
                $0.fileIdentity = nil
            }
        }
    }

    // MARK: - Queue-confined

    private func rearm() {
        guard !state.withLock({ $0.isStopped }) else { return }
        let target = url.resolvingSymlinksInPath()
        // A deeper directory can appear between choosing one and arming its
        // source (mkdir -p), so re-check until the choice is stable.
        var directory = nearestExistingDirectory(for: target.deletingLastPathComponent())
        while directory != state.withLock({ $0.watchedDirectory }) {
            let dirPath = directory.path
            let source = makeSource(path: dirPath, events: [.write, .delete, .rename, .link]) { [weak self] _ in
                self?.directoryChanged()
            }
            state.withLock {
                $0.directorySource?.cancel()
                $0.directorySource = source
                $0.watchedDirectory = directory
            }
            directory = nearestExistingDirectory(for: target.deletingLastPathComponent())
        }
        let identity = Self.identity(of: target.path)
        let needsFileSource = state.withLock {
            $0.fileSource == nil || identity?.dev != $0.fileIdentity?.dev || identity?.ino != $0.fileIdentity?.ino
        }
        if needsFileSource {
            let source: (any DispatchSourceFileSystemObject)? = identity == nil ? nil : makeSource(
                path: target.path,
                events: [.write, .extend, .delete, .rename, .attrib, .revoke]
            ) { [weak self] events in
                self?.fileChanged(events)
            }
            state.withLock {
                $0.fileSource?.cancel()
                $0.fileSource = source
                $0.fileIdentity = identity
            }
        }
    }

    private func directoryChanged() {
        let before = state.withLock { $0.fileIdentity }
        rearm()
        let after = state.withLock { $0.fileIdentity }
        // A rename over the file or a create/delete changes its identity.
        if before?.dev != after?.dev || before?.ino != after?.ino {
            onChange()
        }
    }

    private func fileChanged(_ events: DispatchSource.FileSystemEvent) {
        if !events.isDisjoint(with: [.delete, .rename, .revoke]) {
            state.withLock {
                $0.fileSource?.cancel()
                $0.fileSource = nil
                $0.fileIdentity = nil
            }
            rearm()
        }
        onChange()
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

    private func nearestExistingDirectory(for directory: URL) -> URL {
        var candidate = directory
        var isDirectory: ObjCBool = false
        while !(FileManager.checked.fileExists(atPath: candidate.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        return candidate
    }

    private static func identity(of path: String) -> (dev: dev_t, ino: ino_t)? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return (info.st_dev, info.st_ino)
    }
}

public import CmuxNextCompat
public import CmuxNextDaemon
public import Foundation

/// One push notice from a remote daemon's `fs.watch` subscription (`fs-watch-v1`).
public nonisolated enum RemoteFileWatchEvent: Sendable, Equatable {
    /// The watched file changed; `revision` is the new revision when the daemon sent one.
    case changed(revision: String?)
    /// The watched file was deleted or moved away.
    case deleted
    /// The watcher overflowed or needs a fresh stat/read check.
    case resync
}

/// A live remote `fs.watch` stream and its idempotent teardown handle.
public final class RemoteFileWatchHandle {
    /// The file's revision at the moment the watch attached, when reported by `fs.watch`.
    public let initialRevision: String?
    public let events: AsyncThrowingStream<RemoteFileWatchEvent, any Error>
    private var teardown: (() -> Void)?

    public init(initialRevision: String? = nil, events: AsyncThrowingStream<RemoteFileWatchEvent, any Error>,
                cancel: @escaping () -> Void) {
        self.initialRevision = initialRevision
        self.events = events
        self.teardown = cancel
    }

    public func cancel() {
        guard let teardown else { return }
        self.teardown = nil
        teardown()
    }
}

/// Watches a file on another machine: prefers event-driven `fs.watch` (`fs-watch-v1`) so edits
/// arrive immediately with zero polling traffic, and automatically falls back to `fs.stat` polling
/// every ``interval`` (on the injected clock) when the remote daemon lacks `fs-watch-v1` or the
/// watch stream disconnects (re-attaching `fs.watch` automatically once the machine answers again).
public final class RemoteFileChangeWatch: FilePageWatching {
    /// How the watch is currently tracking the remote file.
    public nonisolated enum Mode: Equatable, Sendable {
        case idle
        case watching
        case polling
    }

    /// How often the fallback poll checks the file's revision.
    public static let interval: Duration = .seconds(2)

    /// The watched file on the machine.
    public let url: URL
    /// The hash last reported (or read at open); a read with the same hash reports nothing.
    public var knownHash: String?
    /// Current watch strategy (`.watching` for event-driven `fs.watch`, `.polling` for `fs.stat` fallback).
    public private(set) var mode: Mode = .idle
    /// Why the machine does not answer now (as the page shows it); nil while it does.
    public private(set) var unavailable: String?

    private let files: RemoteFilePageFiles
    private let inWorkspace: () -> Bool
    private let clock: any Clock<Duration>
    private let onChange: (FileSnapshot?) -> Void
    private let onUnavailable: (String?) -> Void
    private var runTask: Task<Void, Never>?
    private var activeHandle: RemoteFileWatchHandle?
    private var watchUnsupported = false
    private var revision: String?

    init(url: URL, files: RemoteFilePageFiles, inWorkspace: @escaping () -> Bool, clock: any Clock<Duration>,
         onChange: @escaping (FileSnapshot?) -> Void, onUnavailable: @escaping (String?) -> Void) {
        self.url = url
        self.files = files
        self.inWorkspace = inWorkspace
        self.clock = clock
        self.onChange = onChange
        self.onUnavailable = onUnavailable
    }

    public func start() {
        guard runTask == nil else { return }
        if watchUnsupported {
            schedulePoll()
        } else {
            startWatch()
        }
    }

    public func stop() {
        runTask?.cancel()
        runTask = nil
        activeHandle?.cancel()
        activeHandle = nil
        mode = .idle
    }

    /// One poll: the file's revision, then its content when that moved (tests call it directly).
    public func check() async {
        _ = await checkAndReportHealth()
    }

    private func startWatch() {
        // task-owner: owns this tab's active fs.watch subscription; stop() cancels it
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.runWatchSession()
            guard !Task.isCancelled, self.runTask != nil else { return }
            self.schedulePoll()
        }
    }

    private func schedulePoll() {
        mode = .polling
        let clock = clock
        // task-owner: owns this tab's next fallback poll when fs.watch is unavailable; stop() cancels it
        runTask = Task { [weak self] in
            do {
                try await clock.sleep(for: Self.interval) // wakeup-allow: fallback poll when remote daemon lacks fs-watch-v1 or watch stream disconnected
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.runTask != nil else { return }
            let healthy = await self.checkAndReportHealth()
            guard !Task.isCancelled, self.runTask != nil else { return }
            if !self.watchUnsupported && healthy {
                self.startWatch()
            } else {
                self.schedulePoll()
            }
        }
    }

    /// Runs one `fs.watch` session until the stream ends or fails, then yields back to fallback polling.
    private func runWatchSession() async {
        let wasUnavailable = unavailable != nil
        let handle: RemoteFileWatchHandle
        do {
            handle = try await files.client.watch(url.path)
        } catch {
            if Self.isWatchUnsupported(error) {
                watchUnsupported = true
            } else {
                reportWatchFailure(error)
            }
            return
        }
        guard !Task.isCancelled else {
            handle.cancel()
            return
        }
        activeHandle = handle
        mode = .watching
        available()
        defer {
            handle.cancel()
            if activeHandle === handle { activeHandle = nil }
        }
        let knownRevision = revision ?? files.loadedRevision(for: url.path, matchingHash: knownHash)
        if let initial = handle.initialRevision {
            if !wasUnavailable, let knownRevision, initial == knownRevision {
                revision = initial
            } else {
                await reloadIfChanged(hintRevision: initial)
            }
        } else if wasUnavailable || knownRevision == nil {
            await reloadIfChanged(hintRevision: nil)
        }
        do {
            for try await event in handle.events {
                guard !Task.isCancelled else { return }
                await handleWatchEvent(event)
            }
        } catch {
            if Task.isCancelled { return }
            if Self.isWatchUnsupported(error) {
                watchUnsupported = true
            } else {
                reportWatchFailure(error)
            }
        }
    }

    private func handleWatchEvent(_ event: RemoteFileWatchEvent) async {
        switch event {
        case .changed(let nextRevision):
            available()
            if let nextRevision, nextRevision == revision { return }
            await reloadIfChanged(hintRevision: nextRevision)
        case .deleted:
            available()
            revision = nil
            guard knownHash != nil else { return }
            knownHash = nil
            onChange(nil)
        case .resync:
            await check()
        }
    }

    private func reloadIfChanged(hintRevision: String?) async {
        let loaded: (snapshot: FileSnapshot, revision: String?)
        do {
            loaded = try await files.load(url, inWorkspace: inWorkspace())
        } catch .notFound {
            available()
            revision = nil
            guard knownHash != nil else { return }
            knownHash = nil
            onChange(nil)
            return
        } catch .unavailable(let reason) {
            markUnavailable(reason)
            return
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        available()
        revision = loaded.revision ?? hintRevision
        guard loaded.snapshot.hash != knownHash else { return }
        knownHash = loaded.snapshot.hash
        onChange(loaded.snapshot)
    }

    @discardableResult
    private func checkAndReportHealth() async -> Bool {
        let path = url.path
        let stat: FileSystemStatRequest.Response
        do {
            stat = try await files.client.stat(path)
        } catch {
            switch files.openFailure(error) {
            case .notFound:
                available()
                revision = nil
                guard knownHash != nil else { return true }
                knownHash = nil
                onChange(nil)
                return true
            case .unavailable(let reason):
                markUnavailable(reason)
                return false
            case .notFile, .tooLarge:
                available()
                return true
            }
        }
        guard !Task.isCancelled else { return false }
        available()
        guard stat.kind == "symlink" || stat.revision != revision else { return true }
        let snapshot: (snapshot: FileSnapshot, revision: String?)
        do {
            snapshot = try await files.load(url, inWorkspace: inWorkspace())
        } catch {
            // The next poll tries again (the file may be mid-write); the revision stays unseen.
            return true
        }
        guard !Task.isCancelled else { return false }
        revision = snapshot.revision
        guard snapshot.snapshot.hash != knownHash else { return true }
        knownHash = snapshot.snapshot.hash
        onChange(snapshot.snapshot)
        return true
    }

    private func reportWatchFailure(_ error: any Error) {
        if case .unavailable(let reason) = files.openFailure(error) {
            markUnavailable(reason)
        }
    }

    private static func isWatchUnsupported(_ error: any Error) -> Bool {
        if case DaemonError.missingCapabilities = error { return true }
        switch RemoteFilePageFiles.code(of: error) {
        case "fs.unsupported"?, "fs.unavailable"?, "fs.permission_denied"?, "fs.symlink_in_path"?, "remote_denied"?:
            return true
        default:
            return false
        }
    }

    private func markUnavailable(_ reason: String) {
        guard unavailable != reason else { return }
        unavailable = reason
        onUnavailable(reason)
    }

    private func available() {
        guard unavailable != nil else { return }
        unavailable = nil
        onUnavailable(nil)
    }
}

import CmuxNextDaemon
import Foundation

/// Routes `fs-changed`, `fs-watch-ended`, overflow, and disconnect notices from an
/// ``AgentPaneGitLink`` read connection to active ``RemoteFileChangeWatch`` subscribers.
final class RemoteFileWatchRegistry {
    private struct Entry {
        let watchID: String
        let path: String
        let continuation: AsyncThrowingStream<RemoteFileWatchEvent, any Error>.Continuation
    }

    private var entries: [String: Entry] = [:]

    var count: Int { entries.count }

    func register(watchID: String, path: String) -> AsyncThrowingStream<RemoteFileWatchEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<RemoteFileWatchEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
        if let existing = entries.removeValue(forKey: watchID) {
            existing.continuation.finish()
        }
        entries[watchID] = Entry(watchID: watchID, path: path, continuation: continuation)
        return stream
    }

    func unregister(watchID: String) {
        if let entry = entries.removeValue(forKey: watchID) {
            entry.continuation.finish()
        }
    }

    func deliver(_ event: DaemonEvent) {
        switch event {
        case .disconnected, .daemonShutdown:
            handleDisconnect()
            return
        case .connected(_, generationChanged: true):
            handleDisconnect()
            return
        case .overflow:
            for entry in entries.values {
                entry.continuation.yield(.resync)
            }
            return
        default:
            break
        }
        guard let fsEvent = FileSystemWatchEvent.decode(from: event) else { return }
        let matchedIDs: [String]
        if let watchID = fsEvent.watchID {
            matchedIDs = entries[watchID] != nil ? [watchID] : []
        } else if let path = fsEvent.path {
            matchedIDs = entries.values.compactMap { $0.path == path ? $0.watchID : nil }
        } else {
            matchedIDs = []
        }
        for id in matchedIDs {
            guard let entry = entries[id] else { continue }
            switch fsEvent.kind {
            case .changed, .renamed:
                entry.continuation.yield(.changed(revision: fsEvent.revision))
            case .deleted:
                entry.continuation.yield(.deleted)
            case .resync:
                entry.continuation.yield(.resync)
            case .ended:
                entries.removeValue(forKey: id)
                entry.continuation.finish()
            }
        }
    }

    func handleDisconnect() {
        let active = entries.values
        entries.removeAll()
        for entry in active {
            entry.continuation.finish(throwing: DaemonError.connectionClosed(reason: "disconnected"))
        }
    }

    func closeAll() {
        let active = entries.values
        entries.removeAll()
        for entry in active {
            entry.continuation.finish()
        }
    }
}

extension AgentPaneGitLink {
    public func watch(_ path: String) async throws -> RemoteFileWatchHandle {
        let response = try await request(FileSystemWatchRequest(path: path), timeout: Self.fileStatTimeout)
        let watchID = response.watchID
        let stream = fileWatches.register(watchID: watchID, path: path)
        return RemoteFileWatchHandle(initialRevision: response.revision, events: stream) { [weak self] in
            guard let self else { return }
            self.fileWatches.unregister(watchID: watchID)
            // task-owner: one bounded fs.unwatch cleanup when a file watch stops
            Task { [weak self] in
                _ = try? await self?.request(FileSystemUnwatchRequest(watchID: watchID), timeout: Self.fileStatTimeout)
            }
        }
    }
}

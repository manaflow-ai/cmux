import CmuxNextCompat
import CmuxNextDaemon
import Foundation
import Testing
@testable import CmuxNextDaemonService

@MainActor
@Suite(.serialized)
struct RemoteFileChangeWatchTests {
    static let machine = "dev-vm"
    static let path = "/home/cmux/notes.md"

    /// Deterministic manual clock: callers advance each poll sleep explicitly, and we can assert
    /// zero sleeps occurred while event-driven `fs.watch` is active.
    nonisolated final class ManualClock: Clock, Sendable {
        typealias Instant = ContinuousClock.Instant
        typealias Duration = Swift.Duration

        private struct State {
            var sleepCount = 0
            var waiters: [CheckedContinuation<Void, any Error>] = []
        }

        private let state = Mutex(State())
        var now: Instant { ContinuousClock.now }
        var minimumResolution: Duration { .milliseconds(1) }

        var sleepCount: Int { state.withLock { $0.sleepCount } }
        var waitingCount: Int { state.withLock { $0.waiters.count } }

        func sleep(until deadline: Instant, tolerance: Duration?) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let cancelled = Task.isCancelled
                    state.withLock { state in
                        state.sleepCount += 1
                        if cancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            state.waiters.append(continuation)
                        }
                    }
                }
            } onCancel: {
                let toCancel: [CheckedContinuation<Void, any Error>] = state.withLock { state in
                    let copy = state.waiters
                    state.waiters.removeAll()
                    return copy
                }
                for waiter in toCancel {
                    waiter.resume(throwing: CancellationError())
                }
            }
        }

        func advanceOne() {
            let waiter: CheckedContinuation<Void, any Error>? = state.withLock { state in
                guard !state.waiters.isEmpty else { return nil }
                return state.waiters.removeFirst()
            }
            waiter?.resume()
        }
    }

    final class FakeRemoteClient: RemoteFileClient {
        var files: [String: (text: String, revision: Int)] = [:]
        var offline = false
        var supportsWatch = true
        var watchErrorCode: String?
        var statCalls = 0
        var readCalls = 0
        var watchCalls = 0
        var cancelCalls = 0
        var activeContinuation: AsyncThrowingStream<RemoteFileWatchEvent, any Error>.Continuation?

        func set(_ path: String, _ text: String) {
            files[path] = (text, (files[path]?.revision ?? 0) + 1)
        }

        func revision(of path: String) -> String? {
            files[path].map { "r\($0.revision)" }
        }

        func stat(_ path: String) async throws -> FileSystemStatRequest.Response {
            statCalls += 1
            if offline { throw DaemonError.notConnected }
            guard let file = files[path] else {
                throw DaemonError.command(cmd: "fs.stat", message: "not found", code: "fs.not_found")
            }
            return .init(kind: "file", size: UInt64(file.text.utf8.count), revision: "r\(file.revision)")
        }

        func read(_ path: String, maxBytes: Int) async throws -> FileSystemReadRequest.Response {
            readCalls += 1
            if offline { throw DaemonError.notConnected }
            guard let file = files[path] else {
                throw DaemonError.command(cmd: "fs.read", message: "not found", code: "fs.not_found")
            }
            return .init(text: file.text, bytesBase64: nil, truncated: false, size: UInt64(file.text.utf8.count))
        }

        func replace(_ path: String, text: String, expected: String) async throws -> FileSystemReplaceRequest.Response {
            throw DaemonError.notConnected
        }

        func watch(_ path: String) async throws -> RemoteFileWatchHandle {
            watchCalls += 1
            if offline { throw DaemonError.notConnected }
            if !supportsWatch { throw DaemonError.missingCapabilities(["fs-watch-v1"]) }
            if let watchErrorCode {
                throw DaemonError.command(cmd: "fs.watch", message: watchErrorCode, code: watchErrorCode)
            }
            let (stream, continuation) = AsyncThrowingStream<RemoteFileWatchEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
            activeContinuation = continuation
            return RemoteFileWatchHandle(initialRevision: revision(of: path), events: stream) { [weak self] in
                self?.cancelCalls += 1
                continuation.finish()
            }
        }
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            await Task.yield()
        }
    }

    @Test func eventDrivenWatchDeliversChangesAndDeletesWithoutPolling() async throws {
        let client = FakeRemoteClient()
        client.set(Self.path, "one\n")
        let clock = ManualClock()
        let files = RemoteFilePageFiles(client: client, machine: Self.machine)
        var changes: [FileSnapshot?] = []
        var notices: [String?] = []
        let url = URL(fileURLWithPath: Self.path)
        let initial = try await files.read(url, inWorkspace: true)
        let statsBeforeWatch = client.statCalls
        let readsBeforeWatch = client.readCalls
        let watch = try #require(files.watch(
            url, inWorkspace: { true }, clock: clock,
            onChange: { changes.append($0) }, onUnavailable: { notices.append($0) }
        ) as? RemoteFileChangeWatch)
        watch.knownHash = initial.hash
        watch.start()
        await Self.waitUntil { watch.mode == .watching }

        // Event-driven mode: zero polling sleeps and zero extra fs.stat/fs.read calls after attach!
        #expect(clock.sleepCount == 0)
        #expect(client.statCalls == statsBeforeWatch)
        #expect(client.readCalls == readsBeforeWatch)
        #expect(client.watchCalls == 1)

        // Duplicate revision notice skips redundant read.
        client.activeContinuation?.yield(.changed(revision: "r1"))
        await Self.waitUntil { true }
        await Task.yield()
        await Task.yield()
        #expect(client.readCalls == readsBeforeWatch)
        #expect(changes.isEmpty)

        // Real edit on the remote machine arrives immediately via fs.watch event.
        client.set(Self.path, "two\n")
        client.activeContinuation?.yield(.changed(revision: "r2"))
        await Self.waitUntil { changes.count == 1 }
        #expect(changes[0]?.text == "two\n")
        #expect(clock.sleepCount == 0)

        // Delete event arrives immediately without polling.
        client.files[Self.path] = nil
        client.activeContinuation?.yield(.deleted)
        await Self.waitUntil { changes.count == 2 }
        #expect(changes[1] == nil)
        #expect(notices.isEmpty)

        // stop() tears down the watch handle once.
        watch.stop()
        #expect(watch.mode == .idle)
        #expect(client.cancelCalls == 1)
    }

    @Test func unsupportedDaemonFallsBackToPollingWithoutRetryingWatch() async throws {
        let client = FakeRemoteClient()
        client.supportsWatch = false
        client.set(Self.path, "one\n")
        let clock = ManualClock()
        let files = RemoteFilePageFiles(client: client, machine: Self.machine)
        var changes: [FileSnapshot?] = []
        let watch = try #require(files.watch(
            URL(fileURLWithPath: Self.path), inWorkspace: { true }, clock: clock,
            onChange: { changes.append($0) }, onUnavailable: { _ in }
        ) as? RemoteFileChangeWatch)
        watch.knownHash = FileDocument().hash(Data("one\n".utf8))
        watch.start()

        await Self.waitUntil { watch.mode == .polling && clock.waitingCount == 1 }
        #expect(client.watchCalls == 1)

        // File updates on remote; advancing one poll tick picks it up and never retries fs.watch.
        client.set(Self.path, "polled\n")
        clock.advanceOne()
        await Self.waitUntil { changes.count == 1 && clock.waitingCount == 1 }
        #expect(changes[0]?.text == "polled\n")
        #expect(client.watchCalls == 1)
        #expect(watch.mode == .polling)

        watch.stop()
    }

    @Test func disconnectedWatchReportsOfflineFallsBackToPollingAndReattachesOnRecovery() async throws {
        let client = FakeRemoteClient()
        client.set(Self.path, "one\n")
        let clock = ManualClock()
        let files = RemoteFilePageFiles(client: client, machine: Self.machine)
        var changes: [FileSnapshot?] = []
        var notices: [String?] = []
        let watch = try #require(files.watch(
            URL(fileURLWithPath: Self.path), inWorkspace: { true }, clock: clock,
            onChange: { changes.append($0) }, onUnavailable: { notices.append($0) }
        ) as? RemoteFileChangeWatch)
        watch.knownHash = FileDocument().hash(Data("one\n".utf8))
        watch.start()
        await Self.waitUntil { watch.mode == .watching }

        // Connection drops while watching: reports unavailable once and falls back to polling.
        client.offline = true
        client.activeContinuation?.finish(throwing: DaemonError.connectionClosed(reason: "eof"))
        await Self.waitUntil { watch.mode == .polling && clock.waitingCount == 1 }
        #expect(notices.count == 1)
        #expect(notices[0]?.contains(Self.machine) == true)

        // Machine comes back with a new edit: poll succeeds, clears offline, and re-upgrades to .watching.
        client.offline = false
        client.set(Self.path, "recovered\n")
        clock.advanceOne()
        await Self.waitUntil { watch.mode == .watching && changes.count == 1 }
        #expect(changes[0]?.text == "recovered\n")
        #expect(notices.last == .some(nil))
        #expect(client.watchCalls == 2)

        // Subsequent edits arrive via the new event stream with no further polls.
        let sleepsAfterRecovery = clock.sleepCount
        client.set(Self.path, "live-again\n")
        client.activeContinuation?.yield(.changed(revision: "r3"))
        await Self.waitUntil { changes.count == 2 }
        #expect(changes[1]?.text == "live-again\n")
        #expect(clock.sleepCount == sleepsAfterRecovery)

        watch.stop()
    }

    @Test func watchRegistryRoutesEventsAndDisconnectsCleanly() async throws {
        let registry = RemoteFileWatchRegistry()
        let stream = registry.register(watchID: "w-9", path: Self.path)
        #expect(registry.entries.count == 1)

        var received: [RemoteFileWatchEvent] = []
        var caughtDisconnect = false
        // task-owner: collects events from the test stream until disconnect ends it
        let reader = Task {
            do {
                for try await event in stream {
                    received.append(event)
                }
            } catch {
                if case DaemonError.connectionClosed = error { caughtDisconnect = true }
            }
        }

        registry.deliver(.unknown(name: "fs-changed", payload: .object([
            "watch_id": .string("w-9"),
            "kind": .string("modified"),
            "revision": .string("r5"),
        ])))
        registry.deliver(.overflow("lagged"))
        registry.deliver(.unknown(name: "fs-changed", payload: .object([
            "watch_id": .string("other"),
            "kind": .string("deleted"),
        ])))
        registry.deliver(.disconnected(reason: "eof"))

        await reader.value
        #expect(received == [.changed(revision: "r5"), .resync])
        #expect(caughtDisconnect)
        #expect(registry.entries.isEmpty)
    }

    @Test func watchAttachCatchesEditMadeAfterInitialRead() async throws {
        let client = FakeRemoteClient()
        client.set(Self.path, "one\n")
        let clock = ManualClock()
        let files = RemoteFilePageFiles(client: client, machine: Self.machine)
        let url = URL(fileURLWithPath: Self.path)
        let initial = try await files.read(url, inWorkspace: true)

        // An edit lands after the initial read and before fs.watch attaches.
        client.set(Self.path, "edited-in-gap\n")

        var changes: [FileSnapshot?] = []
        let watch = try #require(files.watch(
            url, inWorkspace: { true }, clock: clock,
            onChange: { changes.append($0) }, onUnavailable: { _ in }
        ) as? RemoteFileChangeWatch)
        watch.knownHash = initial.hash
        watch.start()

        await Self.waitUntil { watch.mode == .watching && changes.count == 1 }
        #expect(changes[0]?.text == "edited-in-gap\n")
        #expect(clock.sleepCount == 0)
        watch.stop()
    }

    @Test func symlinkWatchRefusalFallsBackToPolling() async throws {
        let client = FakeRemoteClient()
        client.watchErrorCode = "fs.symlink_in_path"
        client.set(Self.path, "one\n")
        let clock = ManualClock()
        let files = RemoteFilePageFiles(client: client, machine: Self.machine)
        var changes: [FileSnapshot?] = []
        let watch = try #require(files.watch(
            URL(fileURLWithPath: Self.path), inWorkspace: { true }, clock: clock,
            onChange: { changes.append($0) }, onUnavailable: { _ in }
        ) as? RemoteFileChangeWatch)
        watch.knownHash = FileDocument().hash(Data("one\n".utf8))
        watch.start()

        await Self.waitUntil { watch.mode == .polling && clock.waitingCount == 1 }
        #expect(client.watchCalls == 1)

        client.set(Self.path, "target-edited\n")
        clock.advanceOne()
        await Self.waitUntil { changes.count == 1 && clock.waitingCount == 1 }
        #expect(changes[0]?.text == "target-edited\n")
        #expect(client.watchCalls == 1)
        watch.stop()
    }
}

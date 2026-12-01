import Darwin
public import Foundation
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine.chief")

/// Keeps the Chief's engine endpoint file current (`<chief home>/state/engine-endpoint.json`): the
/// file the Chief host reads to reach this app's engine (optchat-chief `engine_port/discovery.rs`).
///
/// ```json
/// {"version":1,"wsUrl":"ws://127.0.0.1:3773","token":"...","expiresAt":"2026-12-01T12:00:00Z"}
/// ```
///
/// The token is a bearer of its own from the engine's token exchange (``EngineAuth``), not the
/// agent pane's. The file is written with mode 0600 into a temporary file and renamed into place,
/// so the Chief never reads half a file. It is written again with a new token before the old one
/// expires and when the engine is ready on a new port, and it is removed when the engine stops for
/// good (``EngineSidecar/stop()``) or the app quits (``removeForAppExit()``). The token never goes
/// in an environment variable, an argument or a log. The file has no `pid`: the sidecar does not
/// publish its process id.
///
/// ```swift
/// let remove = engine.keepChiefEndpoint(file: chiefHome.engineEndpointFile, when: { chiefCanStart() })
/// // at the app's quit:
/// remove()
/// ```
public actor EngineChiefEndpoint {
    /// The endpoint file.
    public nonisolated let file: URL
    private let engine: EngineService
    private let session: URLSession
    private let clock: any Clock<Duration>
    private var watch: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    /// The token this app last wrote. A removal deletes the file only while it still holds it, so
    /// this app never deletes the file of another app that shares the Chief home.
    private nonisolated let written = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// The wait before a failed write is tried again.
    static let retryDelay: Duration = .seconds(10)
    /// How often a token the engine gave no expiry is renewed anyway.
    static let renewalWithoutExpiry: Duration = .seconds(10 * 60)

    /// - Parameters:
    ///   - engine: The app's engine.
    ///   - file: `<chief home>/state/engine-endpoint.json`.
    ///   - clock: Times the token renewals and the retries (a test passes its own).
    public init(engine: EngineService, file: URL, clock: any Clock<Duration> = ContinuousClock()) {
        self.engine = engine
        self.file = file
        self.clock = clock
        session = EngineService.makeSession()
    }

    /// Starts the engine (the Chief needs it even while no agent pane is open) and keeps the file
    /// current from now on. A second call does nothing.
    public func start() {
        guard watch == nil else { return }
        let engine = engine
        // task-owner: this writer's, for the app's life (one engine, one Chief home)
        watch = Task {
            let states = await engine.sidecar.states()
            do {
                _ = try await engine.ready()
            } catch {
                logger.error("engine for the Chief did not start: \(String(describing: error), privacy: .public)")
            }
            for await state in states {
                await self.engineChanged(state)
            }
        }
    }

    /// Removes the file now when it holds this app's token: for the app's quit, which cannot await.
    public nonisolated func removeForAppExit() {
        removeIfWritten()
    }

    // MARK: - Engine states

    private func engineChanged(_ state: EngineState) {
        refresh?.cancel()
        refresh = nil
        switch state {
        case .ready(let endpoint):
            // task-owner: this writer's; the next engine state cancels it
            refresh = Task { await self.keepWritten(for: endpoint) }
        case .stopped:
            removeIfWritten()
        case .starting, .restarting, .failed:
            // The file keeps the old address until the next ready; the Chief retries meanwhile.
            break
        }
    }

    /// Writes the file for the run at `endpoint`, then again before each token expires, until the
    /// run ends (the state stream cancels this task).
    private func keepWritten(for endpoint: EngineEndpoint) async {
        // wakeup-allow: one wait per token lifetime (or per failed try), on the injected clock; cancelled when the run ends
        while !Task.isCancelled {
            let wait: Duration?
            do {
                wait = try await writeOnce(for: endpoint)
            } catch is CancellationError {
                return
            } catch {
                logger.error("engine endpoint for the Chief not written: \(String(describing: error), privacy: .public)")
                wait = Self.retryDelay
            }
            // nil: the run is gone; the next ready writes again.
            guard let wait else { return }
            do {
                // wakeup-allow: the renewal before the token expires (or a retry), on the injected clock
                try await clock.sleep(for: wait)
            } catch {
                return
            }
        }
    }

    /// One write for the run at `endpoint`: a new bearer, then the file. Returns the wait before the
    /// next write; nil when the run is no longer ready.
    private func writeOnce(for endpoint: EngineEndpoint) async throws -> Duration? {
        // Only while this run is ready: `credentials()` starts a stopped engine, and a stop that
        // came after the ready must not start it again from here.
        guard case .ready(let ready) = await engine.sidecar.currentState, ready == endpoint else { return nil }
        let (current, desktopToken, _) = try await engine.sidecar.credentials()
        guard current == endpoint else { return nil }
        let bearer = try await EngineAuth.exchange(desktopToken: desktopToken, endpoint: current, session: session)
        try Task.checkCancellation()
        let record = Record(wsUrl: Self.wsURL(current), token: bearer.token,
                            expiresAt: bearer.refreshAfter.map { Self.timestamp($0) })
        try Self.writeAtomically(try Self.encode(record), to: file)
        written.withLock { $0 = bearer.token }
        logger.info("engine endpoint for the Chief written (port \(current.port, privacy: .public))")
        // EngineAuth's renewal time is a little before the engine's own expiry.
        return bearer.refreshAfter.map { Duration.seconds(max(1, $0.timeIntervalSinceNow)) } ?? Self.renewalWithoutExpiry
    }

    // MARK: - The file

    /// The file's content. `expiresAt` is when this app renews the token (80% of its lifetime,
    /// ``EngineAuth``), a little before the engine's own expiry; nil when the engine gave the token
    /// no expiry (it is renewed every ``renewalWithoutExpiry`` then).
    nonisolated struct Record: Encodable {
        var version = 1
        var wsUrl: String
        var token: String
        var expiresAt: String?
    }

    /// `ws://127.0.0.1:<port>`, without a path; the Chief adds `/ws?orchestrationProtocol=2`.
    nonisolated static func wsURL(_ endpoint: EngineEndpoint) -> String {
        var text = endpoint.wsBase.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    nonisolated static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    nonisolated static func encode(_ record: Record) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(record)
    }

    /// Writes `data` to a new 0600 file beside `file`, then renames it over `file`.
    nonisolated static func writeAtomically(_ data: Data, to file: URL) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            unlink(temporary.path)
            throw error
        }
        guard rename(temporary.path, file.path) == 0 else {
            let renameError = errno
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: renameError) ?? .EIO)
        }
    }

    /// Removes the file when it still holds the token this app wrote last.
    private nonisolated func removeIfWritten() {
        guard let token = written.withLock({ $0 }) else { return }
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["token"] as? String == token else { return }
        unlink(file.path)
        written.withLock { $0 = nil }
        logger.info("engine endpoint for the Chief removed")
    }
}


extension EngineService {
    /// Keeps `file` current for this engine (``EngineChiefEndpoint``) once `wanted` answers true,
    /// and starts the engine then; nothing when it answers false. `wanted` runs once, off the main
    /// actor. Returns what removes the file at the app's quit (it may run on any thread and never
    /// waits).
    public nonisolated func keepChiefEndpoint(file: URL, when wanted: @escaping @Sendable () -> Bool) -> @Sendable () -> Void {
        let endpoint = EngineChiefEndpoint(engine: self, file: file)
        // task-owner: one check, then one hop to start the writer, which owns its tasks for the app's life
        Task.detached(priority: .utility) {
            guard wanted() else { return }
            await endpoint.start()
        }
        return { endpoint.removeForAppExit() }
    }
}

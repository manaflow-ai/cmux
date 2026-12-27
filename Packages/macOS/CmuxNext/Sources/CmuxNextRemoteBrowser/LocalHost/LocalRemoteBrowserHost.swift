import CmuxNextCompat
public import CmuxNextRemoteView
public import Foundation
import Security

/// A remote browser host this app starts on loopback for one remote tab
/// (remote-tab-r2.md, local host): `cmux-remote-browser-host --serve --listen
/// 127.0.0.1:0 --lifeline`. The host binds a free port and writes one
/// `{"listening":"127.0.0.1:PORT"}` line to stdout (the host's launch.rs);
/// `start` returns once that line arrives, or throws when the host exits
/// first. The host's stdin is the lifeline: `stop()` closes it and the host
/// quits. If this app quits or crashes, the kernel closes it the same way, so
/// no host outlives the app and nothing polls or scans processes.
///
/// One host serves one tab (its listener takes one viewer at a time), so each
/// local remote tab gets its own host. The CEF cache and the host log live in
/// a fresh work directory that is removed when the host exits; the host's
/// stderr log stays next to it (`logURL`) for diagnosis.
@MainActor
public final class LocalRemoteBrowserHost {
    /// Why a host did not start.
    public enum Failure: Error, Equatable {
        /// The executable could not be launched.
        case launch(String)
        /// The host exited (or closed stdout) before it listened; `log` is
        /// its stderr log.
        case exitedBeforeListening(log: URL)
        /// The host did not listen within `seconds`; it was stopped.
        case timedOut(seconds: Int, log: URL)
    }

    /// Where the host listens (always 127.0.0.1).
    public let endpoint: RemoteRdLoopbackEndpoint
    /// The per-launch secret (64 hex characters): the host serves only a
    /// viewer whose rd hello carries it as its session token. It reaches the
    /// host as the first line of the lifeline (stdin), never the command line
    /// or the environment, which other local processes can read.
    public let secret: String
    /// The host's process id.
    public let processIdentifier: Int32
    /// The host's stderr log (kept after exit, in the temporary directory).
    public let logURL: URL
    private let process: Process
    /// The write end of the host's stdin; its writes and its close go through the feed's queue.
    private let lifeline: PipeFeed
    /// Kept open, and read for the host's whole life (the bytes after the listening line are
    /// dropped), so a later stdout write neither fails with a closed pipe nor waits on a full one.
    private let output: Pipe
    private let exits: AsyncStream<Int32>
    public private(set) var isStopped = false

    /// The argument list of `--serve` for `pageURL` (the first page).
    /// `--use-mock-keychain` reaches Chromium through argv, so a host binary built without
    /// that switch in rb_shim.mm never waits on the login Keychain and http(s) pages load.
    public static func arguments(pageURL: URL?) -> [String] {
        ["--serve", "--listen", "127.0.0.1:0", "--lifeline", "--use-mock-keychain"]
            + (pageURL.map { ["--url", $0.absoluteString] } ?? [])
    }

    /// How long a host may take to listen (a cold CEF start on a loaded Mac
    /// takes seconds, not minutes).
    public static let defaultStartTimeout: Duration = .seconds(60)

    /// Launches `executable` and returns once it listens. `workRoot` holds
    /// the per-host work directory (the CEF cache) and the host log. A host
    /// that does not listen within `timeout` (measured on `clock`) is
    /// stopped and `start` throws `Failure.timedOut`.
    public static func start(
        executable: URL, pageURL: URL?, workRoot: URL = FileManager.default.temporaryDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: Duration = LocalRemoteBrowserHost.defaultStartTimeout, clock: any Clock<Duration> = ContinuousClock(),
        secret: String? = nil
    ) async throws -> LocalRemoteBrowserHost {
        guard let secret = secret ?? Self.makeSecret() else {
            throw Failure.launch("no random bytes for the session secret")
        }
        let name = "cmux-rb-host-\(UUID().uuidString)"
        let work = workRoot.appending(path: name, directoryHint: .isDirectory)
        let log = workRoot.appending(path: "\(name).log")
        let launcher = LocalRemoteBrowserHostLauncher(executable: executable, arguments: arguments(pageURL: pageURL), environment: environment)
        let started = try await launcher.spawn(work: work, log: log)
        // The secret goes on the feed's queue, never the main actor's thread: a pipe write can
        // wait (the kernel's pipe memory used up), as ProcessRunner's did for 391 s (2026-11-09).
        let lifeline = PipeFeed(started.inputWrite)
        lifeline.write(Data((secret + "\n").utf8))
        // The start deadline: when it fires first, stopping the host ends its
        // stdout, which ends the read below. Cancelled once the host listens.
        let deadline = StartDeadline()
        let deadlineTask = Task {
            do {
                // wakeup-allow: one-shot bounded start deadline on the injected clock, cancelled when the host listens or exits.
                try await clock.sleep(for: timeout)
            } catch {
                return
            }
            // A sleep can end at the moment `start` cancels it (the host
            // listened). Both run on the main actor, so a cancelled task here
            // means the host listened or exited: never stop it then.
            guard !Task.isCancelled else { return }
            deadline.fired = true
            lifeline.close()
            started.process.terminate()
        }
        defer { deadlineTask.cancel() }
        // Ends at the first listening line, or when the host's stdout ends (the host exited).
        let listening = await launcher.readListeningLine(from: started.chunks)
        deadlineTask.cancel()
        guard let listening, !deadline.fired else {
            lifeline.close()
            if deadline.fired {
                throw Failure.timedOut(seconds: Int(timeout.components.seconds), log: log)
            }
            throw Failure.exitedBeforeListening(log: log)
        }
        // task-owner: reads and drops the host's stdout after the listening line; it ends when the host exits
        let chunks = started.chunks
        Task.detached { for await _ in chunks {} }
        return LocalRemoteBrowserHost(endpoint: listening.endpoint, secret: secret, process: started.process, lifeline: lifeline,
                                      output: started.output, exits: started.exits, logURL: log)
    }

    private init(endpoint: RemoteRdLoopbackEndpoint, secret: String, process: Process, lifeline: PipeFeed, output: Pipe,
                 exits: AsyncStream<Int32>, logURL: URL) {
        self.endpoint = endpoint
        self.secret = secret
        self.process = process
        processIdentifier = process.processIdentifier
        self.lifeline = lifeline
        self.output = output
        self.exits = exits
        self.logURL = logURL
    }

    /// 32 bytes from `SecRandomCopyBytes` as 64 lowercase hex characters
    /// (the rd session token format); nil when the generator fails, and then
    /// no host starts.
    private nonisolated static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    public nonisolated static func makeSecret() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let table = Self.hexDigits
        return String(unsafeUninitializedCapacity: 64) { buffer in
            for i in 0..<32 {
                let byte = bytes[i]
                buffer[i &* 2] = table[Int(byte >> 4)]
                buffer[i &* 2 &+ 1] = table[Int(byte & 0x0F)]
            }
            return 64
        }
    }

    /// Closes the lifeline; the host quits on its own (idempotent).
    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        lifeline.close()
    }

    /// The host's exit status once it exited (nil when it was already read).
    public func exitStatus() async -> Int32? {
        for await status in exits { return status }
        return nil
    }
}

/// Whether a host's start deadline fired (main actor).
@MainActor
private final class StartDeadline {
    var fired = false
}

/// Off-main process launcher and stdout listening-line reader for ``LocalRemoteBrowserHost``.
package nonisolated struct LocalRemoteBrowserHostLauncher: Sendable {
    let executable: URL
    let arguments: [String]
    let environment: [String: String]

    package init(executable: URL, arguments: [String], environment: [String: String]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }

    struct StartedHost: Sendable {
        let process: Process
        let inputWrite: FileHandle
        let output: Pipe
        let chunks: AsyncStream<Data>
        let exits: AsyncStream<Int32>
    }

    @concurrent func spawn(work: URL, log: URL) async throws -> StartedHost {
        let cache = work.appending(path: "cache", directoryHint: .isDirectory)
        do {
            try FileManager.checked.createDirectory(at: cache, withIntermediateDirectories: true)
            _ = FileManager.checked.createFile(atPath: log.path, contents: nil)
        } catch {
            throw LocalRemoteBrowserHost.Failure.launch(String(describing: error))
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var childEnvironment = environment
        childEnvironment["CMUX_RB_CACHE_DIR"] = cache.path
        process.environment = childEnvironment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let errorLog = try? FileHandle(forWritingTo: log)
        process.standardError = errorLog ?? FileHandle.nullDevice
        // The host's stdout is read for the host's whole life: the listening line below, then what
        // it prints after that, dropped (nobody else reads it, and a full pipe, 64 KB, stops the
        // host in its next write). Not `bytes`: Foundation reads every `bytes` reader in the app
        // one at a time, so one that waits on a quiet pipe keeps the others from reading
        // (``FileHandle/readyChunks()``).
        let outputReader = output.fileHandleForReading
        let (chunks, stopReading) = outputReader.readyChunks()
        let (exits, exited) = AsyncStream.makeStream(of: Int32.self, bufferingPolicy: .bufferingNewest(1))
        process.terminationHandler = { @Sendable finished in
            try? FileManager.checked.removeItem(at: work)
            // The host is gone: the reading stops and our read end closes, also when a helper
            // it left behind still holds the pipe open.
            stopReading()
            try? outputReader.close()
            exited.yield(finished.terminationStatus)
            exited.finish()
        }
        do {
            try process.run()
        } catch {
            stopReading()
            try? FileManager.checked.removeItem(at: work)
            throw LocalRemoteBrowserHost.Failure.launch(String(describing: error))
        }
        // The child holds its own ends now; closing ours makes the host's
        // stdin end only when `lifeline` closes and stdout end at host exit.
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? errorLog?.close()
        return StartedHost(process: process, inputWrite: input.fileHandleForWriting, output: output, chunks: chunks, exits: exits)
    }

    @concurrent package func readListeningLine(from chunks: AsyncStream<Data>) async -> RemoteBrowserHostListening? {
        var pending = Data()
        for await chunk in chunks {
            pending.append(chunk)
            var offset = pending.startIndex
            while let newline = pending[offset...].firstIndex(of: 0x0A) {
                let line = String(decoding: pending[offset..<newline], as: UTF8.self)
                offset = pending.index(after: newline)
                if let listening = RemoteBrowserHostListening(line: line) { return listening }
            }
            if offset > pending.startIndex { pending.removeSubrange(pending.startIndex..<offset) }
        }
        return nil
    }
}

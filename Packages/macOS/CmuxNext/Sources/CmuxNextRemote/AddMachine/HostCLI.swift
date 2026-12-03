import CmuxNextCloud
import CmuxNextCompat
public import Foundation

/// Why a run ended without its report line.
public struct HostCLIStop: LocalizedError, Equatable, Sendable {
    /// The exit status, or nil when the process did not start.
    public var status: Int32?
    /// The last line the process wrote to stderr, or the launch error.
    public var message: String

    public init(status: Int32?, message: String) {
        self.status = status
        self.message = message
    }

    /// The process's own words (the Add Machine card shows it on the step that stopped).
    public var errorDescription: String? { message }
}

/// Runs the app's own `cmux-tui` (the binary `DaemonLauncher` resolves) for the Add Machine card and
/// hands its stdout over line by line as the pipe delivers it, never by polling. Cancelling the
/// consumer terminates the process.
public struct HostCLI: Sendable {
    public let binary: URL
    public let environment: @Sendable () async -> [String: String]

    public init(binary: URL, environment: @escaping @Sendable () async -> [String: String]) {
        self.binary = binary
        self.environment = environment
    }

    /// `host candidates --json [--probe]`: the Tailscale peers' JSON, nil when there is no Tailscale,
    /// or the run failed or timed out. Without `probe` it is one local tailscale call; `--probe` also
    /// tries ssh to the user's own machines (at most 32, eight at a time, 5 s each).
    public func candidates(probe: Bool) async -> Data? {
        let argv = [binary.path, "acp", "host", "candidates", "--json"] + (probe ? ["--probe"] : [])
        guard let result = try? await SSHProcessRunner.run(argv, environment: await Self.grouped(environment()),
                                                           deadline: .seconds(probe ? 30 : 15), label: "host candidates",
                                                           stop: Self.stop),
              result.status == 0 else { return nil }
        return Data(result.stdout.utf8)
    }

    /// Whether key-only ssh reaches `host` now, for the Add Machine field as the person types: `ssh -o BatchMode=yes
    /// HOST true`, the options `host candidates --probe` uses (`probe_argv`), so a known host's key is checked and
    /// never updated. A host whose key this Mac has not seen yet gets one more try that trusts the key for that try
    /// only (known_hosts untouched; the Add click records it, as enroll's `--accept-new-host-key` does).
    public func reach(_ host: String) async -> HostReach {
        let environment = await Self.grouped(environment())
        let strict = await Self.ssh(host, ["-o", "StrictHostKeyChecking=yes"], environment: environment)
        guard strict.reason == .hostKeyUnknown else { return strict }
        let trial = await Self.ssh(host, ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                                          "-o", "GlobalKnownHostsFile=/dev/null"], environment: environment)
        return trial.reason == .ready ? HostReach(.newHostKey) : trial
    }

    private static func ssh(_ host: String, _ keys: [String], environment: [String: String]) async -> HostReach {
        let argv = [SSHCommandLine.systemSSH, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "UpdateHostKeys=no",
                    "-o", "LogLevel=ERROR"] + keys + ["--", host, "true"]
        guard let result = try? await SSHProcessRunner.run(argv, environment: environment, deadline: .seconds(8), label: "ssh reach",
                                                           stop: stop) else { return HostReach(.noAnswer) }
        return HostReach.classify(status: result.status, stderr: result.stderr)
    }

    /// The stdout of one short `cmux-tui <arguments>` run that prints JSON (`device list --json`,
    /// `device remove ID --yes --json`); nil when it failed or passed `deadline`.
    public func json(_ arguments: [String], deadline: Duration = .seconds(20), label: String) async -> Data? {
        guard let result = try? await SSHProcessRunner.run([binary.path] + arguments, environment: await Self.grouped(environment()),
                                                           deadline: deadline, label: label, stop: Self.stop),
              result.status == 0 else { return nil }
        return Data(result.stdout.utf8)
    }

    /// One short `cmux-tui <arguments>` run that reads `secret` as one line on its stdin (a cmux
    /// access token for `--cloud-token-stdin`), so no argv, environment or log carries it. Its status
    /// and output, or nil when it did not start or passed `deadline`.
    public func run(_ arguments: [String], secret: String, deadline: Duration = .seconds(20), label: String) async -> SSHProcessResult? {
        let line = Data((secret + "\n").utf8)
        return try? await SSHProcessRunner.run([binary.path] + arguments, input: .writer { fd in
            line.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while offset < bytes.count {
                    let wrote = write(fd, base + offset, bytes.count - offset)
                    if wrote <= 0 { return }
                    offset += wrote
                }
            }
        }, environment: await Self.grouped(environment()), deadline: deadline, label: label, stop: Self.stop)
    }

    /// The stdout lines of `cmux-tui <arguments>` (an `acp host enroll|doctor --json` run). A run that
    /// exits non-zero ends the stream with ``HostCLIStop``; a run whose report says not ok exits
    /// non-zero too, after its report line.
    public func lines(_ arguments: [String]) -> AsyncThrowingStream<String, any Error> {
        let binary = binary, environment = environment
        // A run writes a line per step and a report; the cap only bounds a runaway writer.
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(1024)) { continuation in
            let process = Process(), gate = RunGate()
            // task-owner: ends when the process starts, or with the stream's cancel
            let start = Task {
                let env = await Self.grouped(environment())
                Self.run(process, gate: gate, binary: binary, arguments: arguments, environment: env, into: continuation)
            }
            continuation.onTermination = { _ in
                start.cancel()
                // Before the start: it sees the gate closed and never runs. After it: stopped here.
                if gate.close(), process.isRunning { Self.stop(process) }
            }
        }
    }

    /// The run's environment, asking it to lead its own process group (acpmux
    /// `lead_process_group_if_asked`), so ``stop(_:)`` reaches the ssh it starts.
    nonisolated static func grouped(_ environment: [String: String]) -> [String: String] {
        environment.merging(["ACPMUX_PROCESS_GROUP": "1"]) { _, new in new }
    }

    /// SIGTERM to the run's process group when it leads one, so the ssh and scp it started stop with
    /// it; else to the process alone (never the app's own group).
    nonisolated static func stop(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        kill(getpgid(pid) == pid ? -pid : pid, SIGTERM)
    }

    private static func run(_ process: Process, gate: RunGate, binary: URL, arguments: [String], environment: [String: String],
                            into continuation: AsyncThrowingStream<String, any Error>.Continuation) {
        process.executableURL = binary
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let lines = LineSink(), errors = LineSink(keep: 16)
        let stdoutEnded = ExitLatch()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            // concurrency-allow: readabilityHandler runs on Foundation's pipe queue, never main; data is ready.
            switch handle.readReady() {
            case .bytes(let data): for line in lines.append(data) { continuation.yield(line) }
            case .retry: return
            case .end:
                handle.readabilityHandler = nil
                for line in lines.flush() { continuation.yield(line) }
                stdoutEnded.finish(0)
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            // concurrency-allow: readabilityHandler runs on Foundation's pipe queue, never main; data is ready.
            switch handle.readReady() {
            case .bytes(let data): _ = errors.append(data)
            case .retry: return
            case .end: handle.readabilityHandler = nil
            }
        }
        // Both readers stop and both read ends close once the run is over. End of file alone does
        // not do it: an ssh the run left behind with the pipes open (a ControlPersist master) never
        // ends them, and each run would keep two pipes and two readers for as long as it lives.
        let readers = [stdout.fileHandleForReading, stderr.fileHandleForReading]
        let closeOutput: @Sendable () -> Void = {
            for reader in readers {
                reader.readabilityHandler = nil
                try? reader.close()
            }
        }
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            // task-owner: one wait for stdout's last bytes after the exit, bounded
            Task {
                // Output can trail the exit; never wait for it unbounded.
                _ = try? await withDeadline(.milliseconds(500), label: "host output") { await stdoutEnded.awaitValue() }
                closeOutput()
                if status == 0 {
                    continuation.finish()
                } else {
                    let message = errors.tail
                    continuation.finish(throwing: HostCLIStop(status: status, message: message))
                }
            }
        }
        // The stream may end (Cancel) at any point up to here; the gate decides under one lock
        // whether this start still runs, and a cancel that lands after it stops the process.
        do {
            try gate.start { try process.run() }
        } catch is CancellationError {
            // No process, so no exit to close the pipes at.
            closeOutput()
            continuation.finish(throwing: CancellationError())
        } catch {
            closeOutput()
            continuation.finish(throwing: HostCLIStop(status: nil, message: error.localizedDescription))
        }
    }
}

/// Orders a run's start against its stream's end: ``start(_:)`` runs the launch only while the gate
/// is open, under the same lock ``close()`` takes, so a cancel either comes first (no launch) or
/// after the launch (``close()`` says it started, and the caller stops the process).
final class RunGate: Sendable {
    private let state = Mutex((closed: false, started: false))

    /// Launches unless closed; throws `CancellationError` when it was.
    func start(_ launch: () throws -> Void) throws {
        try state.withLock { state in
            guard !state.closed else { throw CancellationError() }
            try launch()
            state.started = true
        }
    }

    /// Closes the gate; whether the launch already happened (the caller stops the process).
    func close() -> Bool {
        state.withLock { state in
            state.closed = true
            return state.started
        }
    }
}

/// A ``LineBuffer`` the pipe's handlers share across threads.
final class LineSink: Sendable {
    private let buffer: Mutex<LineBuffer>

    init(keep: Int = 0) {
        buffer = Mutex(LineBuffer(keep: keep))
    }

    func append(_ data: Data) -> [String] { buffer.withLock { $0.append(data) } }

    func flush() -> [String] { buffer.withLock { $0.flush() } }

    /// The last non-empty line seen, the unterminated one included.
    var tail: String {
        buffer.withLock { buffer in (buffer.kept + buffer.flush()).last { !$0.isEmpty } ?? "" }
    }
}

/// Splits pipe chunks into lines; a line split across two chunks comes out whole.
struct LineBuffer {
    /// How many of the last lines to keep (stderr's tail); 0 keeps none.
    let keep: Int
    private var pending = Data()
    /// The last lines seen, when asked to keep them (stderr's tail).
    private(set) var kept: [String] = []

    init(keep: Int = 0) {
        self.keep = keep
    }

    /// The complete lines in `data` and what came before it.
    mutating func append(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            lines.append(String(decoding: pending[pending.startIndex..<newline], as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        if keep > 0 {
            kept = Array((kept + lines.map { $0.trimmingCharacters(in: .whitespaces) }).filter { !$0.isEmpty }.suffix(keep))
        }
        return lines
    }

    /// The unterminated last line, if any.
    mutating func flush() -> [String] {
        guard !pending.isEmpty else { return [] }
        defer { pending = Data() }
        return [String(decoding: pending, as: UTF8.self)]
    }
}

/// What one ssh try at a host found (``HostCLI/reach(_:)``).
public nonisolated struct HostReach: Equatable, Sendable {
    public enum Reason: String, Equatable, Sendable {
        /// ssh ran `true` there.
        case ready
        /// ssh ran `true` there with a key this Mac has not recorded yet.
        case newHostKey
        /// The host answered and refused this Mac's keys (or wants a password).
        case needsKey
        /// The name does not resolve.
        case unknownHost
        /// Nothing listens for ssh there.
        case refused
        /// No answer before the timeout.
        case noAnswer
        /// The host's key is not the one this Mac recorded.
        case hostKeyChanged
        /// This Mac has no key recorded for it (only the strict try says so; ``HostCLI/reach(_:)`` tries again).
        case hostKeyUnknown
        case failed
    }

    public var reason: Reason
    /// ssh's last words, for a hover.
    public var detail: String?
    public var ok: Bool { reason == .ready || reason == .newHostKey }

    public init(_ reason: Reason, detail: String? = nil) {
        self.reason = reason
        self.detail = detail
    }

    /// Reads one ssh run's exit and stderr.
    public static func classify(status: Int32, stderr: String) -> HostReach {
        let last = stderr.split(whereSeparator: \.isNewline).last.map(String.init)
        guard status != 0 else { return HostReach(.ready) }
        let text = stderr.lowercased()
        let reason: Reason
        if text.contains("identification has changed") { reason = .hostKeyChanged }
        else if text.contains("host key verification failed") || text.contains("no host key is known") { reason = .hostKeyUnknown }
        else if text.contains("permission denied") || text.contains("too many authentication failures") { reason = .needsKey }
        else if text.contains("could not resolve hostname") || text.contains("name or service not known")
                    || text.contains("nodename nor servname") { reason = .unknownHost }
        else if text.contains("connection refused") { reason = .refused }
        else if text.contains("timed out") || text.contains("no route to host") || text.contains("network is unreachable")
                    || text.contains("host is down") { reason = .noAnswer }
        else { reason = .failed }
        return HostReach(reason, detail: last)
    }
}

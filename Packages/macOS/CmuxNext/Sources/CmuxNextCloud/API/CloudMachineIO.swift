public import CMUXAuthCore
public import CmuxNextWakeups
public import Foundation
import CmuxNextCompat
public import CmuxNextDaemon
import Darwin

/// The bundled cmux-tui, through which the app's daemon Cloud calls go (`cmux cloud api`, cmux-tui
/// `cli/cloud_api.rs`; a Worker machine's exec and file routes are its `machine.io`, which talks to the
/// machine's provider directly with a short-lived client session and falls back to the cmux API's own
/// routes on its own). This type only forwards: one JSON request on the child's stdin (the credential
/// never goes in argv), one JSON answer line back.
public struct CloudMachineIO: Sendable {
    /// The `cmux` binary (`Contents/Resources/bin/cmux`).
    public let binary: URL
    /// Where cmux-tui keeps its client sessions (0700; one 0600 file per machine and person).
    public let cacheDirectory: URL
    /// The app's blocking-work lanes (threading-model.md); a child's output is drained on its own reader thread.
    let work: BackgroundWork
    /// The app's own local daemon connection (``CloudAPIDaemonLink``): a `cmux cloud api` call goes on it, with no
    /// child process and no temp file, whenever it is connected. Nil (tests, a build without one): a child per call.
    let daemonLink: CloudAPIDaemonLink?
    /// The refused calls this machine IO answered, logged once a minute per call and kind (``CloudCallRefusals``).
    let refusals = CloudCallRefusals()

    public init(binary: URL, cacheDirectory: URL, work: BackgroundWork, daemonLink: CloudAPIDaemonLink? = nil) {
        self.binary = binary
        self.cacheDirectory = cacheDirectory
        self.work = work
        self.daemonLink = daemonLink
    }

    /// The app's: the bundled cmux at `bundleResources/bin/cmux` (or the cmux-tui built from source that
    /// `environment`'s `CMUX_NEXT_TUI_BIN` names) and its client sessions in `cloudRoot/client-sessions`.
    /// It touches no file (the Cloud service makes it on the main thread at start): a build without that cmux finds
    /// out on its first call, which throws ``NoAnswer`` (`dispatched` false), never an HTTP fallback.
    public init?(bundleResources: URL?, cloudRoot: URL, work: BackgroundWork, daemonLink: CloudAPIDaemonLink? = nil,
                 environment: [String: String] = ProcessInfo.processInfo.environment) {
        let binary: URL
        if let override = environment[DaemonLauncher.binaryOverrideKey], !override.isEmpty {
            binary = URL(fileURLWithPath: override)
        } else {
            guard let resources = bundleResources else { return nil }
            binary = resources.appendingPathComponent("bin/cmux")
        }
        self.init(binary: binary,
                  cacheDirectory: cloudRoot.appendingPathComponent("client-sessions", isDirectory: true), work: work,
                  daemonLink: daemonLink)
    }

    /// The child gave no answer line. `dispatched` false: it never started (no binary, a cancel first),
    /// so nothing ran.
    /// `dispatched` true: it started and then crashed, timed out or printed nothing usable, so the
    /// operation may have run and a change must not be sent a second time.
    struct NoAnswer: Error { var dispatched: Bool }

    /// The longest call sent on the app's daemon connection. A longer one (a Run's wait, a hand-off's long poll, a large
    /// file) keeps its own child, so no request holds the connection's quiet hand-off for minutes.
    static let socketCallBound: Duration = .seconds(60)

    /// One `cmux cloud api` call (cmux-tui `cli/cloud_api.rs`): `input` (the request JSON), its answer line back.
    /// On the app's daemon connection when it is up (``CloudAPISocketCall``: the same `cloud.<call>` operation the
    /// child would send, without starting one); else on a child's stdin, as ``run(_:arguments:stdin:timeout:work:)``.
    /// Throws ``NoAnswer`` as that does.
    @concurrent func cloudAPI(_ input: Data, timeout: Duration) async throws -> Data {
        if timeout <= Self.socketCallBound, let connection = daemonLink?.connection {
            switch try await CloudAPISocketCall.send(input, on: connection, timeout: timeout) {
            case .answer(let line): return line
            case .noAnswer: throw NoAnswer(dispatched: true)
            case .notSent: break
            }
        }
        return try await Self.run(binary, arguments: ["cloud", "api"], stdin: input, timeout: timeout, work: work)
    }

    /// `cmux cloud web-session` (cmux-tui `cli/cloud_web_session.rs`): a page of the sign-in web origin opened signed in.
    /// `input` is its request JSON (the tokens go on stdin, never in argv); its answer line back.
    public func webSession(_ input: Data) async throws -> Data {
        try await Self.run(binary, arguments: ["cloud", "web-session"], stdin: input, timeout: .seconds(15), work: work)
    }

    /// Runs the child with `stdin` written through a pipe after launch (a file write's request is
    /// larger than a pipe buffer) and its stdout read from a pipe while it writes (``PipeOutput``; no temp file, so
    /// no new path per call for fseventsd to record). Past `timeout` the child is killed and this throws
    /// ``NoAnswer``; so does a child that cannot start. The pipe is made on `work`'s files lane; a lane that refuses
    /// (quit) throws `CancellationError` before the launch.
    @concurrent static func run(_ binary: URL, arguments: [String], stdin: Data, timeout: Duration,
                                work: BackgroundWork) async throws -> Data {
        try Task.checkCancellation()
        let output = try await work.run(.userVisible, mayBlock: .files) { () throws -> PipeOutput in
            do { return try PipeOutput(label: "cmux.cloud.machine-io.stdout") } catch { throw NoAnswer(dispatched: false) }
        }
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.environment = Self.childEnvironment()
        let input = Pipe()
        let reader = input.fileHandleForReading, writer = input.fileHandleForWriting
        // Close-on-exec: no other child this app starts inherits a copy of the request (Process dup2s
        // the read end into this child's stdin, which clears the flag there only).
        _ = fcntl(reader.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writer.fileDescriptor, F_SETFD, FD_CLOEXEC)
        // A child that exits before reading it all makes the write fail (EPIPE), never SIGPIPE the app.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = output.writer
        process.standardError = FileHandle.nullDevice
        // From here on only the child's lock touches the process.
        let child = Child(process)
        let status: Int32? = await withTaskCancellationHandler {
            await withTaskGroup(of: Int32?.self) { group in
                group.addTask {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
                        // Not started (cancelled first, or it could not start): nothing ran, and its exit
                        // handler is never set, so this is the one resume.
                        guard child.launch(exited: { output.exited(); continuation.resume(returning: $0) }) else {
                            output.abandon()
                            continuation.resume(returning: nil)
                            return
                        }
                        output.launched()
                    }
                }
                group.addTask {
                    // wakeup-allow: one-shot deadline (child process timeout)
                    try? await Task.sleep(for: timeout)
                    return Int32.min
                }
                // The request goes in after launch, on its own thread (threading-model.md): the child reads it
                // while it is written, and the write blocks only that thread. It ends when the child has read it all
                // or closed its stdin (EPIPE, never SIGPIPE), which a kill at the deadline or a cancel also does.
                let feeder = Thread {
                    // concurrency-allow: on its own feeder thread after launch; a kill at the deadline or a cancel ends it (EPIPE)
                    try? writer.write(contentsOf: stdin)
                    try? writer.close()
                }
                feeder.name = "cmux.cloud.machine-io.stdin"
                feeder.start()
                defer { group.cancelAll() }
                let first = await group.next() ?? nil
                if first == Int32.min { child.kill() }
                return first == Int32.min ? nil : first
            }
        } onCancel: {
            child.kill()
        }
        try? reader.close()
        guard child.started else { throw NoAnswer(dispatched: false) }
        try Task.checkCancellation()
        guard status != nil else { throw NoAnswer(dispatched: true) }
        return await output.contents()
    }

    /// Child environment with standard Homebrew / user tool directories appended to `PATH` when a
    /// Finder/Dock-launched macOS app lacks them (so `cmux carrier secrets` finds `gh`).
    static func childEnvironment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        let home = env["HOME"] ?? NSHomeDirectory()
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        let extras = ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin"]
        var seen = Set(existing)
        let combined = existing + extras.filter { !$0.isEmpty && seen.insert($0).inserted }
        env["PATH"] = combined.joined(separator: ":")
        return env
    }
}

/// One child run. `Process` is not Sendable, so the process lives inside the lock with the launch and
/// kill state: launch, setting its exit handler, and kill all happen under that one lock, and a kill
/// that comes first is remembered (as ProcessBox does), so a cancel or a deadline before launch means
/// no child ever starts. Sendable by its stored property (a ``Mutex``), not by an unchecked promise.
private final class Child: Sendable {
    private struct State {
        var process: Process
        var launched = false, killed = false
    }

    private let state: Mutex<State>

    init(_ process: sending Process) { state = Mutex(State(process: process)) }

    /// Starts the child unless a kill came first; true when it started. `exited` gets its exit status
    /// and is set only on a child that starts, so it runs at most once and never for one that did not.
    func launch(exited: @escaping @Sendable (Int32) -> Void) -> Bool {
        state.withLock { state in
            if state.killed { return false }
            state.process.terminationHandler = { exited($0.terminationStatus) }
            do {
                OpenDescriptors.noteBudgetSoon(launching: state.process)  // every child launch: a leak shows in the log as it passes the bound
                try state.process.run()
            } catch {
                state.process.terminationHandler = nil
                return false
            }
            state.launched = true
            return true
        }
    }

    var started: Bool { state.withLock { $0.launched } }

    /// SIGKILL to this child only, and only while it runs (never a pid that may be another's by now).
    func kill() {
        state.withLock { state in
            state.killed = true
            guard state.launched, state.process.isRunning else { return }
            let pid = state.process.processIdentifier
            if pid > 0 { _ = Darwin.kill(pid, SIGKILL) }
        }
    }
}

/// A machine's exec, file and SCP calls and the team's network on a Worker machines daemon
/// (``CloudDaemon/workerMachines(baseURL:accessToken:teamID:appVersion:machineIO:installToken:buildSpace:)``), as the
/// person's Stack session in the cmux team (`x-cmux-team`), never the refresh token. Each is one daemon call; the
/// HTTP, its deadlines and the answer's checks are cmux-cloud-api's. The sign-in daemon refuses them before any call
/// (``requireWorker(code:)``).
extension CloudDaemon {
    /// A Worker machine's (the Cloud app server link's) calls on the cmux API Worker (`baseURL`:
    /// ``CloudConfiguration/ownerAPIBaseURL(environment:)``), as the person's Stack session (`accessToken`) in the cmux
    /// team `teamID` (the install token's team claim, the team the app link lists its machines in), like
    /// ``CloudOwnerAPIClient``. Never this Mac's install token for exec or files: a Mac install has no execute grant
    /// (cmux-platform#89). `machineIO`: the bundled cmux every call goes through. `installToken`: this Mac's install
    /// token, for the one call that takes an install, not a session (``listNetworks()``).
    public static func workerMachines(baseURL: URL, accessToken: @escaping @Sendable () async throws -> String,
                                      teamID: @escaping TeamID, appVersion: String = "cmux-next", machineIO: CloudMachineIO? = nil,
                                      installToken: (@Sendable () async throws -> String)? = nil,
                                      buildSpace: CMUXBuildSpaceState = .nightly) -> CloudDaemon {
        var daemon = CloudDaemon(baseURL: baseURL, tokens: { (try await accessToken(), "") }, teamID: teamID, appVersion: appVersion,
                                 sendsStackSession: false, buildSpace: buildSpace)
        daemon.machineIO = machineIO
        daemon.installToken = installToken
        return daemon
    }

    /// cmux-platform's machine routes, named in a decoding failure's context.
    var machinePath: String { "/v1/cloud/machines" }

    /// The daemon's `machine.io` exec (`POST /v1/cloud/machines/{id}/exec`): runs `command` in the machine's shell.
    /// The route caps `timeoutMs` at 5 minutes.
    public func exec(_ id: String, command: String, timeoutMs: Int = 30_000) async throws -> CloudExecResult {
        try await machine("exec", id, ["command": command, "timeout_ms": timeoutMs], timeout: .milliseconds(timeoutMs) + .seconds(5))
    }

    /// ``exec``, asked again while the machine is still coming up: the route waits for a starting machine within the
    /// exec's own time (cmux-platform#2326), and a boot slower than that answers `vm_not_running` (or `vm_busy` during a
    /// snapshot or resize). Rust decides each try and the bound (cmux-cloud-machine `github_setup::retry_after_ms`, op
    /// `cloud_model_github_setup_retry`); any other refusal is thrown as it came. These refusals come before the command
    /// runs, so each try runs it once. Set Up GitHub during boot (Leo, 2026-12-01: "expect that new VMs on creation
    /// already have that sort of thing there").
    public func execWhileComingUp(_ id: String, command: String, timeoutMs: Int) async throws -> CloudExecResult {
        struct Ask: Encodable { var code: String, attempt: Int, elapsedMs: Int }
        struct Wait: Decodable { var retryAfterMs: Int? }
        let clock = ContinuousClock(), began = clock.now
        var backoff = Backoff(initial: .seconds(2), maximum: .seconds(8), jitter: 0.1)
        for attempt in 1..<Self.comingUpTries {
            do {
                return try await exec(id, command: command, timeoutMs: timeoutMs)
            } catch let refusal as CloudAPIError {
                let spent = began.duration(to: clock.now).components
                let elapsedMs = Int(spent.seconds) * 1_000 + Int(spent.attoseconds / 1_000_000_000_000_000)
                guard case .http(_, let code?, _, _, _) = refusal,
                      CloudMachineRules().call("cloud_model_github_setup_retry", Ask(code: code, attempt: attempt, elapsedMs: elapsedMs),
                                               as: Wait.self)?.retryAfterMs != nil else { throw refusal }
                // concurrency-allow: an async Backoff wait suspends this task; it never blocks the main thread
                try await backoff.wait(owner: "cloud exec while the machine comes up")
            }
        }
        return try await exec(id, command: command, timeoutMs: timeoutMs)
    }

    /// The most tries ``execWhileComingUp(_:command:timeoutMs:)`` makes; Rust's time bound ends it first.
    static let comingUpTries = 32

    /// Starts the desktop closure on an existing running Cloud machine: the daemon's
    /// `machine.setup_desktop` (cmux-platform's `POST /v1/cloud/machines/{id}/desktop`). The platform route
    /// performs the root-owned capability repair; the app never asks the guest shell to invent it.
    public func setupDesktop(_ id: String) async throws {
        try requireWorker()
        // The route's own deadline is 30 s in Rust; this one only bounds a child that hangs.
        _ = try await daemon("machine.setup_desktop", ["id": id], timeout: .seconds(60))
    }

    /// Lists a guest directory.
    public func listFiles(_ id: String, path: String) async throws -> [CloudFileEntry] {
        struct List: CloudServerModel {
            static var cloudModelKind: String { "file_entries" }
            var entries: [CloudFileEntry]
            init(from decoder: any Decoder) throws { entries = try [CloudFileEntry](from: decoder) }
        }
        return try await machine("dir", id, ["path": path], timeout: .seconds(20), as: List.self).entries
    }

    /// Reads a guest file; its bytes come back base64 in the JSON answer.
    public func readFile(_ id: String, path: String) async throws -> CloudFileContents {
        try await machine("read", id, ["path": path], timeout: .seconds(120))
    }

    /// Writes a guest file atomically.
    public func writeFile(_ id: String, path: String, data: Data, mode: Int? = nil) async throws {
        var request: [String: any Sendable] = ["path": path, "data_base64": data.base64EncodedString()]
        if let mode { request["mode"] = mode }
        _ = try await machine("write", id, request, timeout: .seconds(120), as: Ignored.self)
    }

    public func makeDirectory(_ id: String, path: String) async throws {
        _ = try await machine("mkdir", id, ["path": path], timeout: .seconds(20), as: Ignored.self)
    }

    public func removeFile(_ id: String, path: String) async throws {
        _ = try await machine("remove", id, ["path": path], timeout: .seconds(120), as: Ignored.self)
    }

    public func statFile(_ id: String, path: String) async throws -> CloudFileStat {
        try await machine("stat", id, ["path": path], timeout: .seconds(20))
    }

    /// Mints a short-lived private SCP route: the daemon's `vm.scp_endpoint` (cmux-platform's
    /// `POST /v1/cloud/machines/{id}/ssh-endpoint`). The public key is the only key material sent; the caller owns the secret.
    public func prepareSCP(_ id: String, publicKey: String) async throws -> CloudSCPEndpoint {
        // Rust answers only a safe route (port 22, user cmux, an ed25519 host key, not expired) and
        // cmux-cloud-machine reads it again; any other answer throws ``CloudAPIError/decoding(_:)``.
        try requireWorker()
        // The route's own deadline is 100 s in Rust; this one only bounds a child that hangs.
        let body = try await daemon("vm.scp_endpoint", ["id": id, "publicKey": publicKey], timeout: .seconds(130))
        return try CloudMachineRules().answer(body, as: CloudSCPEndpoint.self, context: "\(machinePath)/\(id)/ssh-endpoint")
    }

    /// The team's Cloud network: the daemon's `vm.networks` (cmux-platform's `GET /v1/host/network/target`)
    /// on a Worker machines daemon, sent as this Mac's install (`installToken`, auth `worker`; the route
    /// refuses a Stack session), never classic Cloud. A team has one network, named by its team id (what
    /// tunnel attach takes), with its provider mesh as `meshId`; a team with no mesh yet (404) has none.
    public func listNetworks() async throws -> [CloudNetwork] {
        guard !sendsStackSession, let installToken else { throw CloudAPIError.transport("the Cloud network list is a cmux API Worker route") }
        var install = self
        install.tokens = { (try await installToken(), "") }
        let body = try await install.daemon("vm.networks", [:], timeout: .seconds(50), auth: "worker")
        do {
            return try JSONDecoder().decode([CloudNetwork].self, from: body)
        } catch {
            throw CloudAPIError.decoding("cloud.vm.networks: \(error)")
        }
    }

    /// Machine, file, SCP and preview calls are cmux-platform's: the sign-in daemon refuses them with a
    /// 501 before any call, never a wait on a route NEXT does not serve.
    func requireWorker(code: String = "machine.unsupported") throws {
        guard !sendsStackSession else { throw CloudAPIError.http(status: 501, code: code, message: nil) }
    }

    /// The `timedOut` path of a machine operation whose bound ran out: the machine never answered (still starting, or stuck).
    public static let machineNotAnswering = "cloud.machine.io.no_answer"

    /// An answer whose body is not read.
    struct Ignored: Decodable {}

    /// One exec or file operation: refused on the sign-in daemon, else the daemon's `machine.io`
    /// (cmux-cloud-api `machine::worker`: the provider directly with a client session when it can, these
    /// routes otherwise; that choice and every fallback are Rust's), decoded exactly as the route's own
    /// answer. No bundled cmux is `transport` ("cmux is not available"), like every daemon call. A child
    /// that started and gave no answer is never sent again: the op may have run.
    private func machine<T: Decodable>(_ op: String, _ id: String, _ fields: [String: any Sendable], timeout: Duration,
                                       as type: T.Type = T.self) async throws -> T {
        try requireWorker()
        var args = fields
        args["op"] = op
        args["machine"] = id
        // How long this waits, so Rust's resume of a paused machine (its asks again) ends inside it with the
        // machine's own answer ("not running"), never this bound's "cmux did not answer" ("Couldn't reach cmux Cloud").
        let (seconds, attoseconds) = timeout.components
        args["answer_within_ms"] = Int(clamping: max(seconds, 0)) * 1000 + Int(clamping: max(attoseconds, 0) / 1_000_000_000_000_000)
        let body: Data
        do {
            // The child's own HTTP deadlines end first; this one only bounds a child that hangs.
            body = try await daemon("machine.io", args, timeout: timeout + .seconds(30))
        } catch CloudAPIError.timedOut("cloud.machine.io") {
            // The machine, not the network: Leo's NIGHTLY 2026-12-01 read "Check your network" on a machine stuck starting.
            throw CloudAPIError.timedOut(Self.machineNotAnswering)
        }
        if T.self == Ignored.self, let ignored = Ignored() as? T { return ignored }
        return try CloudMachineRules().answer(body, as: T.self, context: "\(machinePath)/\(id)/\(op == "exec" ? "exec" : "fs/\(op)")")
    }
}

extension Optional where Wrapped == CloudMachineIO {
    /// `failure`, counted in this machine IO's ``CloudCallRefusals`` first (`error`: the answer's failure object).
    func noting(_ failure: CloudAPIError, of call: String, _ error: Any?) -> CloudAPIError {
        let error = error as? [String: Any]
        self?.refusals.note(call: call, kind: error?["kind"] as? String, message: error?["message"] as? String)
        return failure
    }
}

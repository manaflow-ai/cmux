public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation
import os

/// The Mac's carrier for the Cloud machines of Cloud Spaces: one `cmux carrier supervise-hub` (cmux-tui
/// `carrier/supervise_hub.rs`) with one session per machine. The Cloud app server asks for a machine's carrier
/// socket (`credential.carrier_socket`, ``CloudCredentialRelay/CarrierSocket``) when `cloud.machine.connect` runs;
/// this answers with the hub's serving socket, which dials the machine over the relay (outbound WebSocket).
///
/// - Only a machine a Cloud Space session allowed (``allow(_:)``) gets a socket; any other is `cloud.machine.not_found`.
/// - A `read_token` line gets the serve's environment from `credential` (the access token is never logged).
/// - The hub starts at the first socket ask and its stdin closes when its last session stops, so it exits.
/// - No timer: a connect waits for the hub's `resume` line; the hub's own deadlines bound it, and its exit
///   fails every waiter.
public actor CloudCarrierHub {
    public typealias Refusal = CloudCredentialRelay.CarrierRefusal

    /// The serve environment of one token read.
    public enum Credential: Sendable {
        /// `CMUX_CLOUD_API_URL`, `CMUX_CLOUD_ACCESS_TOKEN`, `CMUX_CLOUD_TEAM`, `CMUX_TUI_STATE_DIR`.
        case environment([String: String])
        /// The account that opened the session ended.
        case fenced
        /// No token now, and why.
        case failed(String)
    }

    /// The hub's argv after the bundled CLI.
    public static let arguments = ["carrier", "supervise-hub"]

    private let cli: @Sendable () async -> URL?
    private let socketPath: @Sendable (String) -> String
    private let credential: @Sendable () async -> Credential
    private var process: ChildProcess?
    private var allowed: Set<String> = []
    private var sessions: [String: UInt64] = [:]
    private var lastID: UInt64 = 0
    private var waiters: [UInt64: (session: UInt64, resume: CheckedContinuation<Result<String, Refusal>, Never>)] = [:]
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.carrier")

    /// - Parameters:
    ///   - cli: The bundled `cmux`.
    ///   - socketPath: The serving socket of a machine (`CloudPaths.linkSocket(machineID:)`).
    ///   - credential: The serve's environment, read at each `read_token`.
    public init(cli: @escaping @Sendable () async -> URL?, socketPath: @escaping @Sendable (String) -> String,
                credential: @escaping @Sendable () async -> Credential) {
        self.cli = cli
        self.socketPath = socketPath
        self.credential = credential
    }

    /// Lets `machine` get a carrier socket (its Cloud Space session exists).
    public func allow(_ machine: String) { allowed.insert(machine) }

    /// The carrier socket of `machine`, or why there is none (the relay's ``CloudCredentialRelay/CarrierSocket``).
    public func socket(_ machine: String) async -> Result<String, Refusal> {
        guard allowed.contains(machine) else {
            return .failure(Refusal(code: "cloud.machine.not_found", message: "no Cloud Space session of \(machine)"))
        }
        guard let session = await session(of: machine) else {
            return .failure(Refusal(code: "unavailable", message: "cmux carrier supervise-hub did not start", retryable: true))
        }
        lastID &+= 1
        let waiter = lastID
        return await withCheckedContinuation { resume in
            waiters[waiter] = (session, resume)
            guard send(session, ["connect": waiter, "keep_refusal": false]) else {
                finish(waiter, .failure(Refusal(code: "unavailable", message: "cmux carrier supervise-hub did not take the connect", retryable: true)))
                return
            }
        }
    }

    /// Ends `machine`'s serve while it is paused; the next connect starts another.
    public func park(_ machine: String) {
        guard let session = sessions[machine] else { return }
        _ = send(session, ["park": true])
    }

    /// Ends `machine`'s session for good (its machine was deleted) and stops answering for it.
    public func stop(_ machine: String) {
        allowed.remove(machine)
        guard let session = sessions.removeValue(forKey: machine) else { return }
        _ = write(["close": session])
        closeWhenIdle()
    }

    /// The account ended: every serve ends and no machine gets a socket until a session allows it again.
    public func accountEnded() {
        for session in sessions.values { _ = send(session, ["account_ended": true]) }
        allowed.removeAll()
        sessions.removeAll()
        closeWhenIdle()
    }

    private func session(of machine: String) async -> UInt64? {
        if let session = sessions[machine] { return session }
        guard let process = await running() else { return nil }
        lastID &+= 1
        let session = lastID
        guard let line = Self.line(["open": session, "machine": machine, "socket": socketPath(machine)]),
              process.writeInput(line: line, patience: .seconds(2)) else { return nil }
        sessions[machine] = session
        return session
    }

    private func running() async -> ChildProcess? {
        if let process { return process }
        guard let cli = await cli() else { return nil }
        let child = ChildProcess(executable: cli, arguments: Self.arguments, stderrBuffer: 4096)
        do {
            try child.startHoldingInput()
        } catch {
            logger.error("carrier hub did not start: \(String(describing: error), privacy: .public)")
            return nil
        }
        process = child
        // task-owner: reads the hub's lines until it exits; its end fails what still waits.
        Task { [weak self] in
            for await line in child.stderrLines { await self?.handle(line) }
            await self?.ended(child)
        }
        return child
    }

    private func handle(_ text: String) async {
        guard let object = Self.object(text) else { return }
        if let session = object["exited"] as? UInt64 ?? object["refused"] as? UInt64 {
            let why = object["why"] as? String ?? "cmux carrier supervise-hub ended the session"
            sessions = sessions.filter { $0.value != session }
            for (id, waiter) in waiters where waiter.session == session {
                finish(id, .failure(Refusal(code: "helper_not_running", message: why, retryable: true)))
            }
            return
        }
        guard let session = object["from"] as? UInt64, let inner = (object["line"] as? String).flatMap(Self.object) else { return }
        if let read = inner["read_token"] as? UInt64 {
            await answerToken(read, session: session)
        } else if let ids = inner["resume"] as? [UInt64] {
            let result: Result<String, Refusal> = (inner["socket"] as? String).map { .success($0) }
                ?? .failure(Self.refusal(inner["error"] as? [String: Any]))
            for id in ids { finish(id, result) }
        } else if let log = inner["log"] as? String {
            logger.notice("\(log, privacy: .public)")
        }
    }

    private func answerToken(_ read: UInt64, session: UInt64) async {
        switch await credential() {
        case .environment(let environment):
            _ = send(session, ["token": read, "env": environment])
        case .fenced:
            _ = send(session, ["token": read, "fenced": true])
        case .failed(let reason):
            _ = send(session, ["token": read, "error": ["kind": "helper_not_running", "reason": reason]])
        }
    }

    private func ended(_ child: ChildProcess) {
        guard process === child else { return }
        process = nil
        sessions.removeAll()
        for id in waiters.keys {
            finish(id, .failure(Refusal(code: "helper_not_running", message: "cmux carrier supervise-hub exited", retryable: true)))
        }
    }

    private func finish(_ waiter: UInt64, _ result: Result<String, Refusal>) {
        waiters.removeValue(forKey: waiter)?.resume.resume(returning: result)
    }

    private func closeWhenIdle() {
        guard sessions.isEmpty else { return }
        process?.closeInput()
    }

    private func send(_ session: UInt64, _ line: [String: Any]) -> Bool {
        guard let text = Self.line(line) else { return false }
        return write(["to": session, "line": text])
    }

    private func write(_ line: [String: Any]) -> Bool {
        guard let process, let text = Self.line(line) else { return false }
        return process.writeInput(line: text, patience: .seconds(2))
    }

    private static func line(_ object: [String: Any]) -> String? {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func object(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    /// The refusal of a `resume` error (`{"kind", "reason" | "message" | "code" …}`, supervise_wire.rs).
    private static func refusal(_ error: [String: Any]?) -> Refusal {
        let kind = error?["kind"] as? String ?? "unavailable"
        let message = error?["reason"] as? String ?? error?["message"] as? String ?? error?["detail"] as? String ?? kind
        return Refusal(code: error?["code"] as? String ?? kind, message: message, retryable: kind == "disconnected" || kind == "helper_not_running")
    }
}

extension CloudCarrierHub {
    /// The app's hub: the bundled `cmux`, `paths`' link sockets and the signed-in account's environment.
    public init(auth: CloudAuth, paths: CloudPaths, cli: BundledExecutable, stateDirectory: URL?, team: @escaping @MainActor () -> String?) {
        self.init(cli: { await cli.resolve() }, socketPath: { paths.linkSocket(machineID: $0) }, credential: { @MainActor in
            await Self.credential(auth: auth, team: team(), stateDirectory: stateDirectory)
        })
    }

    /// The serve environment of the signed-in account: the platform origin, a fresh access token, the machine's Cloud
    /// team and the daemon state folder. Fenced once the account is signed out. The token never reaches a log.
    @MainActor
    public static func credential(auth: CloudAuth, team: String?, stateDirectory: URL?) async -> Credential {
        guard auth.isSignedIn else { return .fenced }
        let token: String
        do {
            token = try await auth.tokens().access
        } catch {
            return .failed("no Cloud access token: \(type(of: error))")
        }
        var environment = ["CMUX_CLOUD_API_URL": auth.configuration.relayAPIBaseURL().absoluteString, "CMUX_CLOUD_ACCESS_TOKEN": token]
        if let team, !team.isEmpty { environment["CMUX_CLOUD_TEAM"] = team }
        if let stateDirectory { environment["CMUX_TUI_STATE_DIR"] = stateDirectory.path }
        return .environment(environment)
    }
}

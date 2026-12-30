public import CmuxNextAgentPane
import CmuxNextCompat
public import CmuxNextDaemon
public import Foundation

/// The agent pane's changes view reads git through the session host:
/// `git.diff`, `git.status`, `git.files.search` and `git.checkpoint.diff` with the chat session's
/// folder as `path`.
/// The reads use a daemon connection of their own. The daemon answers one
/// connection's requests in order, and a read can take seconds in a large
/// repository, so on the control connection it would hold terminal and
/// layout commands behind it. Commits and pushes (`git.commit`,
/// `git.push`) use a second connection, `writes`, for the same reason: a
/// hook or a slow remote holds one for up to two minutes.
public final class AgentPaneGitLink {
    private let daemon: DaemonService
    private let clientName: String
    /// The commits' and pushes' own connection, opened at the first write.
    private var writeLink: AgentPaneGitLink?
    /// The person's own mutations' connection (``userMutate(_:params:idempotencyKey:)``), opened at
    /// the first: it proves itself the app with `hello`, which only that link has.
    private var userLink: AgentPaneGitLink?
    private let hello: ClientHelloIdentity?
    private var opening: Task<DaemonConnection, any Error>?
    /// Active `fs.watch` subscriptions on this link's read connection.
    let fileWatches = RemoteFileWatchRegistry()
    /// Drains the connection's events and delivers `fs-changed` / lifecycle notices to `fileWatches`.
    private var drain: Task<Void, Never>?

    public convenience init(daemon: DaemonService, clientName: String = "cmux-next-agent-git") {
        self.init(daemon: daemon, clientName: clientName, hello: nil)
    }

    private init(daemon: DaemonService, clientName: String, hello: ClientHelloIdentity?) {
        self.daemon = daemon
        self.clientName = clientName
        self.hello = hello
    }

    /// This Mac's link: the Changes view's git writes run here only for a chat it reads.
    public var isLocal: Bool { daemon.isLocal }
    /// The id of the machine whose session host answers (a diff tab's route names it, #76283).
    public var machineID: String { daemon.machineID }

    /// What a session host with `git.fingerprint` advertises; a read that names it is sent only
    /// to such a host (``read(_:params:requiring:)``).
    public nonisolated static let fingerprintCapability = DaemonCapability.gitFingerprint.rawValue

    /// Whether the session host answers `diff.comments.send`, as its last handshake said.
    public var sendsDiffComments: Bool { daemon.identity?.supports(DaemonCapability.diffCommentsSend.rawValue) == true }

    /// Whether the session host supports threaded diff comment mutations and sends.
    public var supportsDiffCommentThreads: Bool {
        daemon.identity?.supports(DaemonCapability.diffCommentsThreads.rawValue) == true
    }

    /// The operation's result as JSON for the page. Throws an
    /// ``AgentPaneGitFailure``: the session host's resource error, or why
    /// the read got no answer (no connection, a timeout).
    public func read(_ request: AgentPaneGitRequest) async throws(AgentPaneGitFailure) -> Data {
        try await read(request.operation, params: request.sessionHostParams, requiring: request.requiredCapability)
    }

    /// Session host read `operation` with `params` as sent (the Files page's `git.files.list`).
    /// With a `capability` (the diff tab's `git.fingerprint`), a session host that does not
    /// advertise it gets no request: the read throws ``AgentPaneGitFailure/unsupported``.
    public func read(_ operation: String, params: [String: JSONValue],
                     requiring capability: String? = nil) async throws(AgentPaneGitFailure) -> Data {
        let connection: DaemonConnection
        do {
            connection = try await self.connection()
        } catch {
            // The link did not open, so nothing was sent.
            throw AgentPaneGitFailure.notConnected
        }
        do {
            let result = try await GitResourceClient(connection: connection).read(operation, params: params, requiring: capability)
            return try await Self.encode(result)
        } catch {
            throw AgentPaneGitFailure(reading: error)
        }
    }

    /// Typed command `request` on the read connection, with its own deadline: a Cloud machine's
    /// `fs.*` reads and writes for a file page (#25581), kept off the control connection as the git
    /// reads are. Throws `DaemonError.notConnected` when the link does not open (nothing was
    /// sent), else the command's own `DaemonError`.
    public func request<R: DaemonRequest>(_ request: R, timeout: Duration) async throws -> R.Response {
        let connection: DaemonConnection
        do {
            connection = try await self.connection()
        } catch {
            throw DaemonError.notConnected
        }
        return try await connection.request(request, timeout: timeout)
    }

    /// A whole diff, status or search result can be megabytes of JSON: encoded off the main actor.
    @concurrent private nonisolated static func encode(_ result: JSONValue) async throws -> Data {
        try JSONCoders.encode(result)
    }

    /// A mutation's params as the page sent them (a comment or review body of any length): decoded off the main actor.
    @concurrent private nonisolated static func object(_ params: Data) async -> [String: JSONValue]? {
        try? JSONCoders.decode([String: JSONValue].self, from: params)
    }

    /// The mutation's `MutationResult` as JSON for the page, run under the
    /// page's idempotency key. Throws like ``read(_:)``; a commit or push
    /// that may have run without an answer is `native.timed_out`, and the
    /// page's retry with the same key reports what it did.
    public func write(_ request: AgentPaneGitWrite, in cwd: String) async throws(AgentPaneGitFailure) -> Data {
        let connection: DaemonConnection
        do {
            let writes = writeLink ?? AgentPaneGitLink(daemon: daemon, clientName: clientName + "-write")
            writeLink = writes
            connection = try await writes.connection()
        } catch {
            throw AgentPaneGitFailure.notConnected
        }
        do {
            let result = try await GitResourceClient(connection: connection)
                .write(request.operation, params: request.sessionHostParams(cwd: cwd), idempotencyKey: request.key)
            return try await Self.encode(result)
        } catch {
            throw AgentPaneGitFailure(reading: error)
        }
    }

    /// Session host mutation `operation` with `params` (a JSON object, as sent), under
    /// `idempotencyKey`, on the write connection (the diff page's `diff.comments.save` and
    /// `.delete`). Throws like ``write(_:in:)``; params that are no JSON object are `native.failed`.
    public func mutate(_ operation: String, params: Data, idempotencyKey: String) async throws(AgentPaneGitFailure) -> Data {
        guard let params = await Self.object(params) else { throw AgentPaneGitFailure.failed }
        let connection: DaemonConnection
        do {
            let writes = writeLink ?? AgentPaneGitLink(daemon: daemon, clientName: clientName + "-write")
            writeLink = writes
            connection = try await writes.connection()
        } catch {
            throw AgentPaneGitFailure.notConnected
        }
        do {
            let result = try await GitResourceClient(connection: connection).write(operation, params: params, idempotencyKey: idempotencyKey)
            return try await Self.encode(result)
        } catch {
            throw AgentPaneGitFailure(reading: error)
        }
    }

    /// Session host mutation `operation` only the person sends (`git.review.post`, a review under
    /// their GitHub account): on a connection of its own that proves itself the verified app, as
    /// the control connection does, so the host takes it as the user's without holding terminal
    /// commands behind it. A daemon the app did not start (another machine's) has no such
    /// connection: `native.not_connected`. Throws like ``mutate(_:params:idempotencyKey:)``.
    public func userMutate(_ operation: String, params: Data, idempotencyKey: String) async throws(AgentPaneGitFailure) -> Data {
        guard let params = await Self.object(params) else { throw AgentPaneGitFailure.failed }
        guard let hello = daemon.clientHello else { throw AgentPaneGitFailure.notConnected }
        let connection: DaemonConnection
        do {
            let user = userLink ?? AgentPaneGitLink(daemon: daemon, clientName: clientName + "-user", hello: hello)
            userLink = user
            connection = try await user.connection()
        } catch {
            throw AgentPaneGitFailure.notConnected
        }
        do {
            let result = try await GitResourceClient(connection: connection).write(operation, params: params, idempotencyKey: idempotencyKey)
            return try await Self.encode(result)
        } catch {
            throw AgentPaneGitFailure(reading: error)
        }
    }

    /// Session host mutation `operation` with `params` under `idempotencyKey`, on the write
    /// connection, answering its `MutationResult` (the palette's git worktree and checkpoint
    /// actions). Throws `DaemonError.notConnected` when the link does not open, else the
    /// mutation's own `DaemonError`, whose message is the session host's reason.
    public func perform(_ operation: String, params: [String: JSONValue], idempotencyKey: String) async throws -> JSONValue {
        let connection: DaemonConnection
        do {
            let writes = writeLink ?? AgentPaneGitLink(daemon: daemon, clientName: clientName + "-write")
            writeLink = writes
            connection = try await writes.connection()
        } catch {
            throw DaemonError.notConnected
        }
        return try await GitResourceClient(connection: connection).write(operation, params: params, idempotencyKey: idempotencyKey)
    }

    /// Opens the connection on the first read; afterwards it reconnects by
    /// itself, finding a restarted daemon through the control connection's
    /// endpoint. A failed open is tried again by the next read.
    fileprivate func connection() async throws -> DaemonConnection {
        let task = opening ?? open()
        opening = task
        do {
            return try await task.value
        } catch {
            if opening == task { opening = nil }
            throw error
        }
    }

    /// Ends the link for good (its machine left the app): closes the connection, which ends the drain.
    public func close() {
        writeLink?.close()
        writeLink = nil
        userLink?.close()
        userLink = nil
        drain?.cancel()
        drain = nil
        fileWatches.closeAll()
        let opening = opening
        self.opening = nil
        // task-owner: one bounded close of a connection nothing else holds
        Task { if let connection = try? await opening?.value { await connection.close() } }
    }

    private func open() -> Task<DaemonConnection, any Error> {
        let daemon = daemon
        let clientName = clientName
        let hello = hello
        return Task {
            let connection = DaemonConnection(
                configuration: DaemonConnection.Configuration(
                    clientName: clientName, treeEvents: .coarse, terminalEnvironment: nil, clientHello: hello),
                endpointProvider: { try await daemon.endpoint() })
            do {
                try await connection.start()
            } catch {
                await connection.close()
                throw error
            }
            drain?.cancel()
            let watches = fileWatches
            // task-owner: drains this connection's subscribe stream and forwards fs.watch events; cancelled on close
            drain = Task { [weak watches] in
                do {
                    for try await envelope in connection.events {
                        guard let watches else { return }
                        watches.deliver(envelope.event)
                    }
                } catch {}
                watches?.handleDisconnect()
            }
            return connection
        }
    }
}

extension AgentPaneGitRequest {
    /// The session host's params (cmux-tui `spec/resource-operations-v2.json`).
    var sessionHostParams: [String: JSONValue] {
        switch self {
        case .diff(let cwd, let scope, let includePatch, let options):
            ["path": .string(cwd), "scope": .string(scope.rawValue), "include_patch": .bool(includePatch)]
                .merging(options.sessionHostParams) { first, _ in first }
        case .status(let cwd):
            ["path": .string(cwd)]
        case .filesSearch(let cwd, let query, let limit):
            ["path": .string(cwd), "query": .string(query), "limit": .number(Double(limit))]
        case .checkpointDiff(let cwd, let from, let to, let includePatch, let options):
            ["path": .string(cwd), "from": .string(from), "include_patch": .bool(includePatch)]
                .merging(to.map { ["to": JSONValue.string($0)] } ?? [:]) { first, _ in first }
                .merging(options.sessionHostParams) { first, _ in first }
        case .worktreeSetup(let cwd, let since):
            ["path": .string(cwd)].merging(since.map { ["since": JSONValue.string($0)] } ?? [:]) { first, _ in first }
        case .branches(let cwd, let limit):
            ["path": .string(cwd)].merging(limit.map { ["limit": JSONValue.number(Double($0))] } ?? [:]) { first, _ in first }
        }
    }
}

extension AgentPaneGitDiffOptions {
    /// `paths` and `context_lines` when the page named them.
    var sessionHostParams: [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if !paths.isEmpty { params["paths"] = .array(paths.map(JSONValue.string)) }
        if let contextLines { params["context_lines"] = .number(Double(contextLines)) }
        if let base, !base.isEmpty { params["base"] = .string(base) }
        return params
    }
}

extension AgentPaneGitWrite {
    /// The session host's params: `cwd` (the pane's session's folder, or a
    /// new chat's folder for a worktree) as `path`; the key travels in the
    /// envelope, not in the params.
    func sessionHostParams(cwd: String) -> [String: JSONValue] {
        switch self {
        case .commit(_, let message, let all, let includeUntracked, let expectedHead, _):
            var params: [String: JSONValue] = ["path": .string(cwd), "message": .string(message)]
            if all { params["all"] = .bool(true) }
            if includeUntracked { params["include_untracked"] = .bool(true) }
            if let expectedHead { params["expected_head"] = .string(expectedHead) }
            return params
        case .push(_, let expectedHead, let setUpstream, _):
            var params: [String: JSONValue] = ["path": .string(cwd)]
            if let expectedHead { params["expected_head"] = .string(expectedHead) }
            if setUpstream { params["set_upstream"] = .bool(true) }
            return params
        case .worktree(_, let name, _):
            var params: [String: JSONValue] = ["path": .string(cwd)]
            if let name { params["name"] = .string(name) }
            return params
        case .worktreeApply:
            return ["path": .string(cwd)]
        case .worktreeRemove(_, let discard, _):
            var params: [String: JSONValue] = ["path": .string(cwd)]
            if discard { params["discard"] = .bool(true) }
            return params
        case .worktreeSetupRun(_, let approve, _):
            var params: [String: JSONValue] = ["path": .string(cwd)]
            if let approve { params["approve"] = .string(approve) }
            return params
        }
    }
}

extension AgentPaneGitFailure {
    /// The failure the page gets for an error of a sent git read. A resource
    /// error the session host answered keeps its code, details and
    /// retryable; a request that may have gone out unanswered (a timeout, the
    /// connection closing while it was pending) is `native.timed_out`.
    nonisolated init(reading error: any Error) {
        switch error {
        case let failure as AgentPaneGitFailure:
            self = failure
        case DaemonError.command(_, _, let code?, let details, let retryable):
            let json = details.flatMap { try? JSONCoders.encode($0) }
            self.init(code: code, details: json, retryable: retryable, origin: .sessionHost)
        case DaemonError.notConnected:
            self = .notConnected
        case DaemonError.missingCapabilities:
            self = .unsupported
        case DaemonError.timedOut, DaemonError.connectionClosed, DaemonError.daemonShutdown:
            self = .timedOut
        default:
            self = .failed
        }
    }
}

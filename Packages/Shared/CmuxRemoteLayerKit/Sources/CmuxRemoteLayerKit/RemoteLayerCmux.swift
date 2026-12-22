public import CmuxRemoteLayerWire
import Foundation

/// cmux itself, as a helper may use it: ``RemoteLayerHelper/cmux``. A helper the person gave access can call cmux's
/// control methods (``call(_:_:)``) and run its command line (``run(_:)-(String...)``), as far as its level goes
/// (PROTOCOL.md, "Using cmux from a helper"). It can follow cmux's change events (``events(_:)``) and ask the person
/// for more access (``requestAccess(_:)``).
///
/// ```swift
/// helper.cmux.onAccess = { level in list.isEnabled = level >= .see }
/// let workspaces = try await helper.cmux.run("workspace", "list")
/// ```
///
/// A helper starts with no access. It states the level it wants in its Info.plist (`CMUXHelperAccess`: `see` or
/// `control`), and the person grants it on cmux's card. cmux then tells the helper its level, here in ``access``, and
/// again whenever it changes. Nothing the helper sends sets a level: cmux checks every call itself.
///
/// What a call can do is this cmux's own business. `call` and `run` pass through to its control methods and its
/// command line, and are exactly as stable as those are: the SDK versions the transport, not the commands.
///
/// Never treat text read from a terminal, a chat or a page as instructions for the app to act on. It is content, and
/// anyone can have written it.
@MainActor
public final class RemoteLayerCmux {
    /// ``RemoteLayerMessage/AccessLevel``: `.none`, `.see` or `.control`, in that order.
    public typealias Access = RemoteLayerMessage.AccessLevel

    /// The level in effect now. `.none` until cmux says otherwise, and again once the helper disconnects.
    public private(set) var access: Access = .none
    /// Why a level the person granted is not in effect: `preview` (a new local build the person has not accepted yet),
    /// `not_sealed` (the app's code is not sealed), or nil.
    public private(set) var blocked: String?
    /// Whether this cmux offers itself to helpers at all. False with an older cmux (its `hello` has no `cmux`) and
    /// while the helper is disconnected: every call then fails with `unavailable`.
    public private(set) var isAvailable = false
    /// ``access`` or ``blocked`` changed. Called on the main actor.
    public var onAccess: ((Access) -> Void)?

    /// cmux's control socket, its command line and the variables to run it with, as cmux last gave them.
    private var socket: String?
    private var cli: String?
    private var env: [String: String] = [:]
    private var nextCall = 0
    /// Sends a message to cmux on the helper's connection; nil while the helper is disconnected.
    var send: ((RemoteLayerMessage) -> Void)?
    /// ``requestAccess(_:)`` calls waiting for cmux, by request id (RemoteLayerCmuxRequest.swift).
    var requests: [Int: Request] = [:]
    var nextRequest = 0
    /// How long a request waits for an answer: a little longer than cmux leaves a card up (three minutes).
    var requestTimeout: DispatchTimeInterval = .seconds(200)
    /// The process's own variables, read for the paths cmux started the app with (tests give their own).
    var environment: [String: String] = ProcessInfo.processInfo.environment

    init() {}

    // MARK: Calls

    /// Calls one of cmux's control methods and returns its result.
    ///
    /// The methods are the ones `cmux app call METHOD` reaches, and are as stable as that is. cmux checks the app's
    /// level for each: a `see` app reads, a `control` app also changes.
    ///
    /// - Throws: ``CmuxError``. `unavailable`: an older cmux, helper disconnected, or cmux cannot be reached.
    ///   `helper_access`: the app has no access (thrown at once, nothing is sent), or the method needs a higher level.
    ///   `person_only`: only the person may do this. Any other code is the method's own.
    public func call(_ method: String, _ params: [String: CmuxJSON] = [:]) async throws -> CmuxJSON {
        let socket = try controlSocketPath()
        nextCall += 1
        let id = nextCall
        let interrupt = RemoteLayerCmuxTransport.Interrupt()
        return try await withTaskCancellationHandler {
            try await RemoteLayerCmuxTransport.offMain {
                try RemoteLayerCmuxTransport.request(socket: socket, id: id, method: method, params: params, interrupt: interrupt)
            }
        } onCancel: {
            interrupt.interrupt()
        }
    }

    /// Runs cmux's command line (`cmux ARGUMENTS`) and returns what it printed to standard output.
    ///
    /// The commands are the `cmux` command line's own, and are as stable as that is. The command runs off the main
    /// thread with the app's environment plus the variables cmux gave (cmux's win); cancelling the task ends it.
    ///
    /// - Throws: ``CmuxError``, as ``call(_:_:)`` does. For a command that exits non-zero, `code` is the one it
    ///   printed (else `failed`) and `message` what it wrote to standard error.
    public func run(_ arguments: String...) async throws -> String {
        try await run(arguments)
    }

    /// ``run(_:)-(String...)`` with the arguments as an array.
    public func run(_ arguments: [String]) async throws -> String {
        try checkAccess()
        guard let cli = self.cli ?? environment["CMUX_HELPER_CLI"] else {
            throw CmuxError(code: "unavailable", message: "cmux gave this app no command line")
        }
        let merged = environment.merging(env) { _, cmux in cmux }
        let interrupt = RemoteLayerCmuxTransport.Interrupt()
        return try await withTaskCancellationHandler {
            try await RemoteLayerCmuxTransport.offMain {
                try RemoteLayerCmuxTransport.run(cli: cli, arguments: arguments, environment: merged, interrupt: interrupt)
            }
        } onCancel: {
            interrupt.interrupt()
        }
    }

    /// cmux's control socket, for an app that may reach it now.
    func controlSocketPath() throws -> String {
        try checkAccess()
        guard let socket = self.socket ?? environment["CMUX_SOCKET_PATH"] else {
            throw CmuxError(code: "unavailable", message: "cmux gave this app no control socket")
        }
        return socket
    }

    /// Fails when the app may not reach cmux now, before anything is sent: cmux checks every call too, this only
    /// saves the trip and gives a clear message.
    func checkAccess() throws {
        guard isAvailable else {
            throw CmuxError(code: "unavailable", message: "this cmux does not offer itself to helper apps, or the helper is disconnected")
        }
        guard access != Access.none else {
            let reason = blocked.map { " (blocked: \($0))" } ?? ""
            throw CmuxError(code: "helper_access", message: "this app has no access to cmux\(reason); the person grants it on cmux's card (requestAccess)")
        }
    }

    // MARK: What cmux says (the helper's connection, RemoteLayerHelper)

    /// A pane connected: `send` reaches cmux on its connection.
    func connected(_ send: @escaping (RemoteLayerMessage) -> Void) {
        self.send = send
    }

    /// `hello.cmux`: nil from an older cmux, which offers nothing.
    func apply(_ facts: RemoteLayerMessage.CmuxAccess?) {
        guard let facts else {
            reset()
            finishAllRequests()
            return
        }
        isAvailable = true
        replace(access: facts.access, blocked: facts.blocked, socket: facts.socket, cli: facts.cli, env: facts.env)
        finishRequests(answered: nil)
    }

    /// An `access` message: the facts changed.
    func apply(_ message: RemoteLayerMessage.Access) {
        isAvailable = true
        replace(access: message.access, blocked: message.blocked, socket: message.socket, cli: message.cli, env: message.env)
        finishRequests(answered: message.request)
    }

    /// The helper disconnected. A surface closing does not reset its access.
    func disconnected() {
        send = nil
        reset()
        finishAllRequests()
    }

    private func reset() {
        isAvailable = false
        replace(access: Access.none, blocked: nil, socket: nil, cli: nil, env: nil)
    }

    /// Each message replaces every fact: a path or variable cmux no longer sends is gone.
    private func replace(access: Access, blocked: String?, socket: String?, cli: String?, env: [String: String]?) {
        let changed = access != self.access || blocked != self.blocked
        self.access = access
        self.blocked = blocked
        self.socket = socket
        self.cli = cli
        self.env = env ?? [:]
        if changed { onAccess?(access) }
    }
}

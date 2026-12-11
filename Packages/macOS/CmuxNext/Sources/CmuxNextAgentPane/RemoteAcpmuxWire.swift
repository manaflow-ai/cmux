public import Foundation
import CmuxNextCompat
import CmuxNextWakeups
import os

/// The wire of a chat whose acpmux runs on another machine: it answers the page's acpmux
/// JSON-RPC (already checked by ``AgentPaneTransport``) with typed calls on the owning session
/// daemon (``AgentSessionRemoteClient``), and turns the daemon's pushes back into acpmux
/// notifications, so the page's own connect, replay and reconnect logic runs unchanged.
///
/// Only the chat's own session is served: `initialize`, `_acpmux/status`, `_acpmux/watch` (that
/// one session and the chats it started there, `agent-session-children-v1`, read-only), `_acpmux/attach`, `_acpmux/events`, `_acpmux/detach`, `session/prompt` (text
/// blocks only), `session/cancel`, `_acpmux/permission_respond` and the folder trust question
/// (`acp.trust.get`/`acp.trust.set`, through the daemon's `agent-session-trust`, cx-1bhjj; the
/// relay already holds a set that trusts to the person's fresh gesture), and who is in the chat
/// (`_acpmux/typing` and `_acpmux/view` out, `_acpmux/presence` back, `agent-session-presence-v1`;
/// an observer never types), a Cloud chat's own sign-in (`_acpmux/agent_login/*`, through the
/// daemon's `agent-session-login`, `agent-session-login-v1`; never on an observation), and the
/// person's model, mode and option picks (`session/set_model`,
/// `session/set_mode`, `session/set_config_option`, through the daemon's `agent-session-set-*`,
/// `agent-session-settings-v1`; the host already checked their gesture and full-access rule),
/// the composer's inline `/btw` (`_acpmux/btw` with `inline: true`, through the daemon's
/// `agent-session-btw`, `agent-session-btw-v1`; the host already checked its gesture; never on an
/// observation), and New side chat and `/side [prompt]` (`_acpmux/side_chat`, through the daemon's
/// `agent-session-side`, `agent-session-side-v1`: the side chat runs on that machine, in the chat's
/// folder there, and opens beside the chat as a local one does), and Fork from here through a
/// finished turn (`acp.session.fork`, through the daemon's `agent-session-fork`,
/// `agent-session-fork-v1`: the fork stays on that machine and opens in its own tab). Every other method, and any frame that names another session, is answered
/// `remote.unsupported`: nothing on the other machine reads a folder or spawns a process from here.
///
/// A new chat's wire (``init(start:)``) has no session yet: its page's first `session/new` (the
/// first send, cx-k21v) starts the chat on that machine through the host's start
/// (`agent-session-start`, policy `ask`) once, and the wire then serves that one session. No
/// session exists on the other machine before that send.
public nonisolated final class RemoteAcpmuxWire: AcpmuxPaneWire {
    /// JSON-RPC `code` and `data.code` of a refused method.
    public static let unsupportedCode = -32601
    public static let unsupported = "remote.unsupported"
    public static let readOnly = "agent_session.read_only"
    /// A sign-in step acpmux refused (its reason in `data.reason`).
    public static let loginRefused = "agent_login.refused"
    /// A side question acpmux refused (its reason in `data.reason`).
    public static let btwRefused = "btw.refused"

    /// Starts a new chat on the other machine in `cwd` with `harness` (the page's `session/new`
    /// values; nil leaves the host's own choice) and answers its attachment and session.
    public typealias Start = @Sendable (_ cwd: String?, _ harness: String?, _ model: String?) async throws
        -> (client: any AgentSessionRemoteClient, session: String, surface: UInt64)
    /// The trust of `cwd` on the other machine (acpmux's `acp.trust.get` reply), or with `level`
    /// the person's answer recorded there (`acp.trust.set`).
    public typealias Trust = @Sendable (_ cwd: String, _ level: String?, _ homeChosen: Bool) async throws -> Data
    /// One step of a new chat's agent sign-in on its machine before the chat has a session (the
    /// daemon's `agent-session-login` on the tab's unbound surface, `agent-session-login-machine-v1`,
    /// hq#11225): acpmux's answer, or `{refused: {reason}}`. `fields` are the daemon's (`agent`,
    /// `login_id`, `code`, `key`); the code and key are never logged.
    public typealias MachineLogin = @Sendable (_ op: String, _ fields: [String: String]) async throws -> Data
    /// The relay's mark on a Trust answer for a home folder the person chose there.
    public static let homeChosenParam = "cmuxHomeChosen"
    /// Whether the chat's machine is the person's own Cloud VM now: the link's Cloud API owner
    /// answer holds, and that machine's daemon starts any agent on it
    /// (`agent-session-start-owner-cloud-v1`). Read at each `initialize`; the page then lets a
    /// Codex or opencode chat send (`ownerCloud`, remoteEditing.ts).
    public typealias OwnerCloud = @Sendable () async -> Bool
    /// Notes a chat's own summary (an acpmux session summary) read on machine `host` (the tab's `install:<id>`) in the
    /// app's turn store (`AgentTurnStateStore.noteRemote(_:host:machine:)`), which this target cannot see.
    public typealias ChatNoted = @MainActor @Sendable (_ summary: [String: Any], _ host: String) -> Void
    /// Whether the chat's machine is the person's own right now (a Cloud VM: the Cloud API's owner answer on its link, read
    /// at each note and never kept). A wire with none notes for any machine it attaches to (an SSH machine the person added).
    public typealias ChatOwned = @Sendable () async -> Bool
    /// A one-shot Cloud repository request on the tab's owning daemon connection.
    public typealias CloudRepository = @Sendable (String, [String: any Sendable], Duration?) async throws -> Data
    /// Runs one allowed call an agent in the chat made on its machine (``CloudCallerPolicy``,
    /// cmux#66086) on the workspace and tab that show the chat here; answers its JSON result.
    /// It throws an ``AgentSessionRemoteError`` the agent reads when the write fails.
    public typealias HostCall = @Sendable (CloudCallerPolicy.Action) async throws -> [String: String]
    public typealias CloudRepositoryStart = @Sendable (UInt64, String, [String: any Sendable], Duration?) async throws -> Data

    /// `agent-session-start-owner-cloud-v1`: on a Cloud VM, `vm_kind: "owner"` starts any agent (the
    /// person's own disposable VM is the boundary). Only a Cloud VM's daemon serves it, so it is no
    /// `DaemonCapability` case (check-app-capability-references.py `CONDITIONAL`, like `fs-v1`).
    public static let ownerCloudCapability = "agent-session-start-owner-cloud-v1"

    /// A Cloud machine's ``OwnerCloud`` from its link's owner answer (the running link id while the
    /// Cloud API says the caller owns it, else nil), when its daemon serves the owner start
    /// (`served`). Nil for a machine that is not a Cloud one, or a daemon that does not serve it.
    public static func ownerCloud(_ ownerLink: (@Sendable () async -> Int?)?, served: Bool) -> OwnerCloud? {
        guard let ownerLink, served else { return nil }
        return { await ownerLink() != nil }
    }

    private struct State {
        var onFrame: (@Sendable (String) -> Void)?
        var onClose: (@Sendable (Int, String) -> Void)?
        var closed = false
        /// acpmux's id of the session (an attach page names it; the tab may hold a name).
        var resolved: String?
        /// The session's daemon attachment; nil until a new chat's start answered.
        var client: (any AgentSessionRemoteClient)?
        /// The session the tab shows (its store record, or the one this wire started).
        var session: String?
        var surface: UInt64?
        /// A `session/new` is starting the chat (one at a time).
        var starting = false
        /// The latest model, mode or option pick: the next one waits for it, so picks reach the
        /// daemon in the order the person made them (a model switch can reset its options).
        var lastPick: Task<Void, Never>?
        /// The ``Milestone``s already told, each once.
        var told: Set<String> = []
        /// The latest ``noteChat(_:)``: an older note whose owner check answered later is dropped, never written over it.
        var noted = 0
        /// Where ``noteChat(_:)`` last delivered (each host and session id it noted): the detach on close goes to the same.
        var notedAt: [(host: String, session: String)] = []
    }

    /// The token of this wire on each note (`AgentTurnStateStore.wireKey`): the store holds a Cloud chat's turn state
    /// while some wire that noted it is attached.
    public static let wireKey = "cmuxWire"
    /// A note that this wire detached (`AgentTurnStateStore.detachedKey`), sent once when it closes.
    public static let detachedKey = "cmuxDetached"
    private let wireToken = UUID().uuidString

    // A wire released without a close (its page went away) still detaches from the chats it noted.
    deinit { _ = close() }

    /// A new chat's first prompt out (`prompt`), its start answered (`start`) and its agent's first text
    /// (`first token`), each told once: a Cloud send's timeline to the first token (CmuxNextCloud
    /// `CloudSendTimeline`, cmux#45953). Names only.
    public typealias Milestone = @Sendable (_ step: String) -> Void

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.remote")
    private let start: Start?
    private let trust: Trust?
    private let ownerCloud: OwnerCloud?
    /// Capabilities advertised in `initialize` (from the live daemon when `known`, else probed from `client`).
    private let capabilities: RemoteWireCapabilities
    /// Whether this pane can use the machine's sign-in. For a Cloud machine the App checks ownership.
    private let machineSignIn: Bool
    /// A new chat's sign-in on its machine while it has no session (a start refused because its
    /// agent is not signed in there): its `initialize` names `agent_login_machine`, and a login step
    /// that names no session goes here. Nil for a machine whose daemon cannot.
    private let machineLogin: MachineLogin?
    /// Tells the App that the machine completed a Claude sign-in.
    private let claudeSignedIn: (@Sendable () async -> Void)?
    private let cloudRepositoryRequest: CloudRepository?
    private let cloudRepositoryStart: CloudRepositoryStart?
    private let host: String?
    private let chatNoted: ChatNoted?
    private let chatOwned: ChatOwned?
    private let hostCall: HostCall?
    private let milestone: Milestone?
    /// What a prompt waits for before it goes out (``promptGate``): a Cloud chat's credential restore, which runs beside the
    /// handshake so the chat draws at once, but must reach the machine before a turn needs it. Nil: prompts go at once.
    private let beforePrompt: (@Sendable () async -> Void)?
    /// The daemon's own store host (`registry:<id>`) when the tab's `host` names another (an
    /// `install:` tab of that machine): its links are noted under both, so a lookup by either finds them.
    private let linksAlias: String?
    private let state: Mutex<State>

    /// The wire of the chat `session` (its store record), through `client`.
    public init(client: any AgentSessionRemoteClient, session: String, host: String? = nil, linksAlias: String? = nil,
                trust: Trust? = nil, ownerCloud: OwnerCloud? = nil, cloudRepository: CloudRepository? = nil,
                cloudRepositoryStart: CloudRepositoryStart? = nil, servesLogin: Bool = false, servesSide: Bool = false,
                servesFork: Bool = false, knownCapabilities: Bool = false, machineSignIn: Bool = true,
                claudeSignedIn: (@Sendable () async -> Void)? = nil, chatNoted: ChatNoted? = nil, chatOwned: ChatOwned? = nil,
                hostCall: HostCall? = nil, beforePrompt: (@Sendable () async -> Void)? = nil) {
        start = nil
        self.beforePrompt = beforePrompt
        self.chatNoted = chatNoted
        self.chatOwned = chatOwned
        self.hostCall = hostCall
        milestone = nil
        capabilities = RemoteWireCapabilities(login: servesLogin, side: servesSide, fork: servesFork, known: knownCapabilities)
        self.machineSignIn = machineSignIn
        machineLogin = nil
        self.claudeSignedIn = claudeSignedIn
        self.host = host
        self.linksAlias = linksAlias
        self.trust = trust
        self.ownerCloud = ownerCloud
        self.cloudRepositoryRequest = cloudRepository
        self.cloudRepositoryStart = cloudRepositoryStart
        // carve-out: the wire's callbacks are synchronous (AcpmuxPaneWire), so its state is a Mutex, not an actor.
        state = Mutex(State(client: client, session: session))
    }

    /// The wire of a new chat that has no session yet: the page's first `session/new` runs `start`.
    public init(start: @escaping Start, host: String? = nil, linksAlias: String? = nil, trust: Trust? = nil,
                ownerCloud: OwnerCloud? = nil, cloudRepository: CloudRepository? = nil,
                cloudRepositoryStart: CloudRepositoryStart? = nil, servesLogin: Bool = false, servesSide: Bool = false,
                servesFork: Bool = false, machineSignIn: Bool = true, machineLogin: MachineLogin? = nil,
                claudeSignedIn: (@Sendable () async -> Void)? = nil, milestone: Milestone? = nil,
                chatNoted: ChatNoted? = nil, chatOwned: ChatOwned? = nil, hostCall: HostCall? = nil) {
        self.start = start
        beforePrompt = nil
        self.chatNoted = chatNoted
        self.chatOwned = chatOwned
        self.hostCall = hostCall
        self.milestone = milestone
        capabilities = RemoteWireCapabilities(login: servesLogin && machineSignIn, side: servesSide, fork: servesFork, known: true)
        self.machineSignIn = machineSignIn
        self.claudeSignedIn = claudeSignedIn
        self.machineLogin = machineSignIn ? machineLogin : nil
        self.host = host
        self.linksAlias = linksAlias
        self.trust = trust
        self.ownerCloud = ownerCloud
        self.cloudRepositoryRequest = cloudRepository
        self.cloudRepositoryStart = cloudRepositoryStart
        // carve-out: the wire's callbacks are synchronous (AcpmuxPaneWire), so its state is a Mutex, not an actor.
        state = Mutex(State())
    }

    public func open(onFrame: @escaping @Sendable (String) -> Void,
                     onClose: @escaping @Sendable (Int, String) -> Void) async throws {
        state.withLock { state in
            state.onFrame = onFrame
            state.onClose = onClose
        }
    }

    public func send(_ text: String, completion: @escaping @Sendable (Bool) -> Void) {
        guard !state.withLock({ $0.closed }),
              let frame = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let method = frame["method"] as? String else { return completion(false) }
        completion(true)
        let id = frame["id"].flatMap(Self.idText)
        let params = frame["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            // `acp.trust.set` listed: the person answers the folder question here (acpmux never
            // lists it, so a remote browser's page still cannot).
            let extensions = trust == nil ? [] : ["acp.trust.set"]
            let client = state.withLock { $0.client }
            let queryClient = client != nil && !capabilities.known
            let sessionless = client == nil && machineLogin != nil
            guard ownerCloud != nil || queryClient else {
                return reply(id, Self.initialized(extensions: extensions, ownerCloud: false, login: capabilities.login && machineSignIn,
                                                  side: capabilities.side, fork: capabilities.fork, machineLogin: sessionless))
            }
            // task-owner: one owner-answer and capability read per initialize; its reply ends it
            Task { [weak self, ownerCloud, capabilities, machineSignIn] in
                let (isOwned, login, side, fork) = await RemoteWireCapabilities.resolve(
                    known: capabilities, machineSignIn: machineSignIn, ownerCloud: ownerCloud, client: client)
                self?.reply(id, Self.initialized(extensions: extensions, ownerCloud: isOwned, login: login, side: side,
                                                 fork: fork, machineLogin: sessionless))
            }
        case "_acpmux/status":
            reply(id, ["peers": [Any]()])
        case "session/new":
            startChat(id, params)
        case "acp.trust.get", "acp.trust.set":
            let level = params["level"] as? String
            guard let trust, params["sessionId"] == nil || names(params["sessionId"]),
                  let cwd = params["cwd"] as? String, cwd.hasPrefix("/"), (method == "acp.trust.get") == (level == nil) else {
                return refuse(id, method)
            }
            // task-owner: one daemon call per trust question or answer; its reply ends it
            Task { [weak self] in
                do {
                    let answer = try await trust(cwd, level, params[Self.homeChosenParam] as? String == "true")
                    self?.emit(id.map { #"{"jsonrpc":"2.0","id":\#($0),"result":"# + String(decoding: answer, as: UTF8.self) + "}" })
                } catch {
                    let refused = error as? AgentSessionRemoteError
                    self?.fail(id, code: refused?.code ?? Self.unsupported, message: refused?.message ?? String(describing: error))
                }
            }
        case "session/cancel":
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            run(id) { client in try await client.cancel(); return Data("{}".utf8) }
        case "_acpmux/detach":
            run(id) { client in await client.detach(); return Data("{}".utf8) }
        case "_acpmux/typing":
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            guard names(params["sessionId"]), let on = params["on"] as? Bool else { return refuse(id, method) }
            run(id) { client in try await client.typing(on); return Data("{}".utf8) }
        case "_acpmux/view":
            guard names(params["sessionId"]), let visible = params["visible"] as? Bool else { return refuse(id, method) }
            let attending = params["attending"] as? Bool
            let seenSeq = (params["seenSeq"] as? NSNumber).flatMap { UInt64(exactly: $0) }
            // acpmux's answer goes to the page as it came: `readThrough` (the person read the chat on
            // another device) and `lastReturn` (what came since they looked), cmux#75990.
            run(id) { client in
                let answer = try await client.view(visible, attending: attending, seenSeq: seenSeq)
                return answer.isEmpty ? Data("{}".utf8) : answer
            }
        case "_acpmux/watch" where state.withLock({ $0.client == nil }):
            // A new chat before its first send: no session on that machine yet.
            reply(id, ["sessions": [Any]()])
        case "_acpmux/watch", "_acpmux/attach", "_acpmux/events":
            guard method == "_acpmux/watch" || names(params["sessionId"]) else { return refuse(id, method) }
            let page = Self.page(params, method: method)
            run(id) { [weak self] client in
                guard let self else { throw AgentSessionRemoteError(code: Self.unsupported, message: "closed") }
                return try await self.page(method, page, client: client)
            }
        case "link.inspect":
            // Remote paths are classified by the host that owns the chat. Image paths are
            // deliberately marked readable so ReplyImage starts `image.load`; the local app
            // never probes or resolves the same spelling here. Ordinary path chips remain
            // outside this machine's roots and are shown as elsewhere/locked by the page.
            let paths = (params["paths"] as? [String] ?? []).reduce(into: [String: Any]()) { result, path in
                if Self.remoteImagePath(path) != nil { result[path] = ["place": "root", "folder": false] }
                else { result[path] = ["place": "outside", "folder": false] }
            }
            reply(id, ["paths": paths, "sites": [:], "policy": [
                "outsideRoots": "text", "remoteImages": "always", "clickFreeImageHosts": [String](),
            ]])
        case "session/prompt":
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            tell("prompt")
            guard names(params["sessionId"]), let blocks = params["prompt"] as? [[String: Any]], !blocks.isEmpty,
                  let content = try? JSONSerialization.data(withJSONObject: blocks) else { return refuse(id, method) }
            let text = Self.text(blocks)
            let meta = (params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
            let prompt = meta?["promptId"] as? String ?? UUID().uuidString.lowercased()
            // The page's steer into the running turn: the owner's or a Cloud team member's (the
            // machine's daemon holds a link guest's for the owner whatever this says).
            let steer = meta?["steer"] as? Bool == true
            let session = state.withLock { $0.session } ?? ""
            run(id) { [weak self, beforePrompt] client in
                if let beforePrompt { await CloudCredentialPromptGate.bounded(beforePrompt) }
                let accepted = if let text { try await client.prompt(id: prompt, text: text, steer: steer) }
                    else { try await client.prompt(id: prompt, content: content, steer: steer) }
                let object = (try? JSONSerialization.jsonObject(with: accepted)) as? [String: Any] ?? [:]
                let turn = object["turn_id"] ?? NSNull()
                var notice: [String: Any] = ["sessionId": session, "promptId": prompt, "turnId": turn, "queued": object["queued"] ?? false]
                if let state = object["state"] as? String { notice["state"] = state }
                if object["awaiting_owner"] as? Bool == true { notice["awaitingOwner"] = true }
                self?.notify("_acpmux/prompt_accepted", notice)
                return Self.json(["_meta": ["acpmux": ["promptId": prompt, "turnId": turn]]])
            }
        case "_acpmux/queue_approve", "_acpmux/queue_decline":
            // The owner's decision on a prompt held for them (a link guest's) in a chat on that
            // machine; the machine's daemon refuses it from anyone but the owner.
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            guard names(params["sessionId"]), let promptID = params["promptId"] as? String, !promptID.isEmpty else { return refuse(id, method) }
            if method == "_acpmux/queue_decline" {
                return run(id) { client in try await client.queueDecline(promptID: promptID) }
            }
            guard let turnID = params["turnId"] as? String, let revision = (params["revision"] as? NSNumber)?.uint64Value else {
                return refuse(id, method)
            }
            run(id) { client in try await client.queueApprove(promptID: promptID, turnID: turnID, revision: revision) }
        case "image.load":
            guard let src = params["src"] as? String, let path = Self.remoteImagePath(src) else {
                return refuse(id, method)
            }
            // The bytes are read by the daemon attached to the chat's host. The local app never
            // resolves this path, so a same-named file on this Mac cannot leak into the reply.
            run(id) { client in
                let data = try await client.media(path: path)
                guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let encoded = object["data"] as? String,
                      let bytes = Data(base64Encoded: encoded),
                      case .success(let source) = await AgentPaneReplyImages.remote(bytes) else {
                    throw AgentSessionRemoteError(code: Self.unsupported, message: "the remote image could not be decoded")
                }
                return Self.json(AgentPaneReply.success(["src": source]))
            }
        case "session/set_model", "session/set_mode", "session/set_config_option":
            // The person's pick (the host checked its gesture and full-access rule, and took its
            // ticket off): that machine's daemon sends it to acpmux on this chat's session only,
            // and acpmux's answer goes back as it is (a config option's names the whole list).
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            guard names(params["sessionId"]), let setting = Self.setting(method, params) else { return refuse(id, method) }
            run(id, afterEarlierPicks: true) { client in
                switch setting {
                case .model(let model): return try await client.setModel(model)
                case .mode(let mode): return try await client.setMode(mode)
                case .config(let config, let value): return try await client.setConfig(id: config, value: value)
                }
            }
        case "_acpmux/context":
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            guard names(params["sessionId"]) else { return refuse(id, method) }
            run(id) { client in try await client.context() }
        case "_acpmux/context_override":
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            guard names(params["sessionId"]), let scope = params["scope"] as? String,
                  params["text"] == nil || params["text"] is NSNull || params["text"] is String,
                  params["partId"] == nil || params["partId"] is NSNull || params["partId"] is String else { return refuse(id, method) }
            // The daemon pins the project directory from the attached session, never the page.
            let text = params["text"] as? String
            let partId = params["partId"] as? String
            run(id, afterEarlierPicks: true) { client in try await client.setContextOverride(scope: scope, text: text, partId: partId) }
        case "_acpmux/agent_login/start", "_acpmux/agent_login/finish", "_acpmux/agent_login/api_key",
             "_acpmux/agent_login/cancel":
            // A Cloud chat's own sign-in on its machine (the failed turn's card): the host already
            // checked the person's click for a start or a key. The daemon pins the chat's session.
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            let client = state.withLock { $0.client }
            // A new chat with no session yet (its start refused because its agent is not signed in
            // there, hq#11225): a step that names no chat signs the agent in on its machine itself.
            let sessionless = client == nil && params["sessionId"] == nil ? machineLogin : nil
            let parsed = sessionless == nil
                ? Self.login(method, params, names: names)
                : Self.login(method, params, names: { $0 == nil })
            guard let (op, fields) = parsed else { return refuse(id, method) }
            let step: @Sendable () async throws -> Data
            if let client {
                step = { try await client.login(op, fields) }
            } else if let sessionless {
                step = { try await sessionless(op, fields) }
            } else {
                return refuse(id, method)
            }
            // task-owner: one sign-in step per frame; its reply ends it
            Task { [weak self] in
                do {
                    let answer = try await step()
                    let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any]
                    guard let refused = object?["refused"] as? [String: Any] else {
                        if op == "finish", object?["agent"] as? String == "claude", object?["signedIn"] as? Bool == true {
                            await self?.claudeSignedIn?()
                        }
                        self?.emit(id.map { #"{"jsonrpc":"2.0","id":\#($0),"result":"# + String(decoding: answer, as: UTF8.self) + "}" })
                        return
                    }
                    // acpmux's reason, as a JSON-RPC error the card words (`data.reason`).
                    let reason = refused["reason"] as? String ?? "failed"
                    self?.fail(id, code: Self.loginRefused, message: "sign-in refused: \(reason)", data: ["reason": reason])
                } catch let error as AgentSessionRemoteError {
                    self?.fail(id, code: error.code, message: error.message)
                } catch {
                    self?.fail(id, code: Self.unsupported, message: String(describing: error))
                }
            }
        case "_acpmux/btw":
            // `/btw <question>` on this chat, answered inline on its machine: the daemon pins the
            // session and owns the read-only side question. A side session to open beside the chat
            // (no `inline`) has no pane here, so only the inline form is served.
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            guard names(params["sessionId"]), params["inline"] as? Bool == true,
                  params["model"] == nil || params["model"] is NSNull,
                  // A guest's second opinion (`targetHarness`) needs another harness the daemon's
                  // verb never starts: refused, not answered by this chat's own harness.
                  params["targetHarness"] == nil || params["targetHarness"] is NSNull,
                  let question = params["question"] as? String,
                  !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let client = state.withLock({ $0.client }) else { return refuse(id, method) }
            // task-owner: one side question per frame; its reply ends it
            Task { [weak self] in
                do {
                    let answer = try await client.btw(question)
                    let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any]
                    guard let refused = object?["refused"] as? [String: Any] else {
                        self?.emit(id.map { #"{"jsonrpc":"2.0","id":\#($0),"result":"# + String(decoding: answer, as: UTF8.self) + "}" })
                        return
                    }
                    let reason = refused["reason"] as? String ?? "failed"
                    self?.fail(id, code: Self.btwRefused, message: "side question refused: \(reason)", data: ["reason": reason])
                } catch let error as AgentSessionRemoteError {
                    self?.fail(id, code: error.code, message: error.message)
                } catch {
                    self?.fail(id, code: Self.unsupported, message: String(describing: error))
                }
            }
        case Self.sideChatMethod:
            sideChat(id, params)
        case Self.forkMethod:
            fork(id, params)
        case "_acpmux/permission_respond":
            guard !isReadOnly else { return refuseReadOnly(id, method) }
            guard names(params["sessionId"]), let permission = params["permissionId"] as? String,
                  let option = params["optionId"] as? String else { return refuse(id, method) }
            // The decision proof the host added (never the page): acpmux on that machine decides.
            let decision = (params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
            let nonce = decision?["decisionNonce"] as? String, proof = decision?["personDecision"] as? String
            // A question's answers and annotations go along unchanged: that machine's acpmux checks
            // them and the proof over them (dropped, the answer was refused there, or counted
            // without the preview the person chose).
            let json = { (key: String) in
                params[key].flatMap { $0 is NSNull ? nil : $0 }
                    .flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }
            }
            let answers = json("answers"), annotations = json("annotations")
            run(id) { client in
                try await client.permission(id: permission, option: option, answers: answers, annotations: annotations,
                                            decisionNonce: nonce, personDecision: proof)
                return Data("{}".utf8)
            }
        default:
            refuse(id, method)
        }
    }

    /// New side chat and `/side [prompt]` of this chat (direct.ts `sideChatOnMachine`), served where the
    /// initialize answer named `side_chat`. The page names this chat and the fork's boundary.
    public static let sideChatMethod = "_acpmux/side_chat"

    /// The boundary and first prompt of a `_acpmux/side_chat` frame: `throughSeq` a whole positive
    /// number, or `live: true` (nil `throughSeq`), never both; nil for any other shape.
    static func sideChatRequest(_ params: [String: Any]) -> (throughSeq: Int?, prompt: String?)? {
        guard params["prompt"] == nil || params["prompt"] is String else { return nil }
        let prompt = (params["prompt"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let live = params["live"] as? Bool == true
        switch (live, params["throughSeq"]) {
        case (true, nil):
            return (nil, prompt)
        case (false, let number as NSNumber) where CFGetTypeID(number) != CFBooleanGetTypeID():
            // A whole positive number only: NSNumber would coerce 6.5 to a turn.
            guard let seq = Int(exactly: number.doubleValue), seq > 0 else { return nil }
            return (seq, prompt)
        default:
            return nil
        }
    }

    /// Opens the side chat on that machine, then notes it as this chat's child, so the host opens
    /// it beside the chat (``AgentPaneSideChat/holds``) once the page asks; only then it answers.
    private func sideChat(_ id: String?, _ params: [String: Any]) {
        guard !isReadOnly else { return refuseReadOnly(id, Self.sideChatMethod) }
        guard names(params["sessionId"]), let request = Self.sideChatRequest(params),
              state.withLock({ $0.client != nil }) else { return refuse(id, Self.sideChatMethod) }
        // acpmux's id of the chat, as the page and the host name it (`tabSessionId`).
        let parent = state.withLock { $0.resolved ?? $0.session } ?? ""
        let linksHost = host, alias = linksAlias.flatMap { $0 != host ? $0 : nil }
        run(id) { client in
            let answer = try await client.side(throughSeq: request.throughSeq, prompt: request.prompt,
                                               promptID: UUID().uuidString.lowercased())
            guard let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any],
                  let side = object["sessionId"] as? String, !side.isEmpty else {
                throw AgentSessionRemoteError(code: "agent_session.refused", message: "no side chat opened")
            }
            // The daemon's answer, never the page's: under the tab's host and the daemon's own.
            await Self.noteChild(side, parent: parent, hosts: [linksHost] + (alias.map { [$0] } ?? []))
            // `notSent`: acpmux did not take the prompt; the page opens the side chat and keeps it.
            var reply: [String: Any] = ["sessionId": side]
            if request.prompt != nil, object["prompted"] as? Bool != true {
                reply["notSent"] = object["notSent"] as? String ?? "agent_session.refused"
            }
            return Self.json(reply)
        }
    }

    /// Fork from here and Fork Conversation (direct.ts `fork`): the page's `acp.session.fork` through
    /// one finished turn or of the chat as it is now, served where the initialize answer listed it.
    public static let forkMethod = "acp.session.fork"

    /// The boundary of an `acp.session.fork` frame: a whole positive `throughSeq`, or `live: true`
    /// (`throughSeq` nil, the chat as it is now), never both; nil for any other shape and for a fork
    /// onto another harness or model, a subagent's or a before-prompt fork, which that machine's
    /// daemon does not take from here.
    static func forkBoundary(_ params: [String: Any]) -> (throughSeq: Int?, prompt: String?)? {
        guard params["harness"] == nil, params["model"] == nil, params["subagentId"] == nil,
              params["beforePromptId"] == nil, params["prompt"] == nil else { return nil }
        // The side chat's boundary rule; a fork takes no prompt.
        return sideChatRequest(params)
    }

    /// Forks the chat on that machine through `throughSeq` (nil: as it is now), then notes the fork as this chat's
    /// child, so the host opens it in its own tab once the page asks (`chat.openTab`); only then it answers.
    private func fork(_ id: String?, _ params: [String: Any]) {
        guard !isReadOnly else { return refuseReadOnly(id, Self.forkMethod) }
        guard names(params["sessionId"]), let boundary = Self.forkBoundary(params),
              state.withLock({ $0.client != nil }) else { return refuse(id, Self.forkMethod) }
        let throughSeq = boundary.throughSeq
        // acpmux's id of the chat, as the page and the host name it (`tabSessionId`).
        let parent = state.withLock { $0.resolved ?? $0.session } ?? ""
        let linksHost = host, alias = linksAlias.flatMap { $0 != host ? $0 : nil }
        run(id) { client in
            let answer = try await client.fork(throughSeq: throughSeq)
            guard let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any],
                  let forked = object["sessionId"] as? String, !forked.isEmpty else {
                throw AgentSessionRemoteError(code: "agent_session.refused", message: "no fork made")
            }
            // The daemon's answer, never the page's: under the tab's host and the daemon's own.
            await Self.noteChild(forked, parent: parent, hosts: [linksHost] + (alias.map { [$0] } ?? []))
            return Self.json(["sessionId": forked])
        }
    }

    /// Notes a chat the daemon opened from this one (a side chat or a fork) as `parent`'s child under
    /// each of `hosts` (two writes to the links store, before the page asks the host to open it).
    @MainActor private static func noteChild(_ child: String, parent: String, hosts: [String?]) {
        for host in hosts { RemoteAgentSessionLinks.shared.noteFork(child, parent: parent, host: host) }
    }

    public func cancel(code: Int, reason: String) {
        guard close(), let client = state.withLock({ $0.client }) else { return }
        // task-owner: ends the daemon attachment once; nothing waits on it
        Task { await client.close() }
    }

    public func loadRemoteImage(_ path: String) async throws -> Data {
        guard let client = state.withLock({ $0.client }) else {
            throw AgentSessionRemoteError(code: Self.unsupported, message: "the remote chat has no session")
        }
        return try await client.media(path: path)
    }

    public func loadRemoteMediaRange(_ path: String, offset: Int, length: Int, handle: String?) async throws -> Data {
        guard let client = state.withLock({ $0.client }) else {
            throw AgentSessionRemoteError(code: Self.unsupported, message: "the remote chat has no session")
        }
        return try await client.mediaRange(path: path, offset: offset, length: length, handle: handle)
    }

    /// A login frame as the daemon's `agent-session-login` step: its `op` and fields; nil when a
    /// field is missing or not text, or a frame that names a chat names another than this one.
    static func login(_ method: String, _ params: [String: Any], names: (Any?) -> Bool) -> (String, [String: String])? {
        let text = { (key: String) in (params[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        // Every step the page sends names this chat; the daemon pins it again on that machine.
        guard names(params["sessionId"]) else { return nil }
        switch method {
        case "_acpmux/agent_login/start":
            guard let agent = text("agent") else { return nil }
            return ("start", ["agent": agent])
        case "_acpmux/agent_login/finish":
            guard let login = text("loginId") else { return nil }
            var fields = ["login_id": login]
            if params["code"] != nil {
                guard let code = text("code") else { return nil }
                fields["code"] = code
            }
            return ("finish", fields)
        case "_acpmux/agent_login/api_key":
            guard let agent = text("agent"), let key = text("key") else { return nil }
            return ("api_key", ["agent": agent, "key": key])
        case "_acpmux/agent_login/cancel":
            guard let login = text("loginId") else { return nil }
            return ("cancel", ["login_id": login])
        default:
            return nil
        }
    }

    public func cloudRepository(method: String, params: [String: any Sendable], timeout: Duration?) async throws -> Data {
        if let cloudRepositoryRequest {
            return try await cloudRepositoryRequest(method, params, timeout)
        }
        guard let cloudRepositoryStart, let surface = state.withLock({ $0.surface }) else {
            throw AgentSessionRemoteError(code: Self.unsupported, message: "the remote chat has no Cloud repository route")
        }
        return try await cloudRepositoryStart(surface, method, params, timeout)
    }

    /// What a setting frame asks for; nil when a value is missing or not text.
    enum Setting: Sendable, Equatable {
        case model(String)
        case mode(String)
        case config(String, String)
    }

    static func setting(_ method: String, _ params: [String: Any]) -> Setting? {
        let text = { (key: String) in (params[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        switch method {
        case "session/set_model": return text("modelId").map(Setting.model)
        case "session/set_mode": return text("modeId").map(Setting.mode)
        case "session/set_config_option":
            guard let config = text("configId"), let value = text("value") else { return nil }
            return .config(config, value)
        default: return nil
        }
    }

    // MARK: Start

    /// A new chat's `session/new` (its first send): starts the chat on that machine once and
    /// answers its session. Refused on a wire that already has a session, while a start runs, and
    /// for an adopt (an outside chat of this Mac never moves there). A refused start leaves no
    /// session, so the next send (a person's action) may start again; nothing retries by itself.
    private func startChat(_ id: String?, _ params: [String: Any]) {
        let acpmux = (params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
        // Why a start is refused (nil: it runs), for the log line that a chat stuck in "starting" leaves.
        let refused: String? = start == nil ? "no-start" : acpmux?["adopt"] != nil ? "adopt" : state.withLock { state -> String? in
            if state.closed { return "closed" }
            if state.client != nil { return "has-session" }
            if state.starting { return "already-starting" }
            state.starting = true
            return nil
        }
        guard let start, refused == nil else {
            Self.logger.notice("remote chat start refused reason=\(refused ?? "", privacy: .public)")
            return refuse(id, "session/new")
        }
        let cwd = (params["cwd"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil }
        let harness = (acpmux?["harness"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let model = (acpmux?["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // One line when a start begins and one when it ends, with its time: a chat that stays in "starting" shows
        // whether its page sent the start and whether the other machine answered it. No folder, prompt or model.
        Self.logger.notice("remote chat start began harness=\(harness ?? "default", privacy: .private(mask: .hash))")
        let began = ContinuousClock.now
        // task-owner: the one start of this wire's chat; its reply ends it
        Task { [weak self] in
            do {
                let (client, session, surface) = try await start(cwd, harness, model)
                guard let self else { await client.close(); return }
                let open = state.withLock { state -> Bool in
                    state.starting = false
                    guard !state.closed else { return false }
                    (state.client, state.session, state.surface) = (client, session, surface)
                    return true
                }
                Self.logger.notice("remote chat start answered session=\(session, privacy: .public) open=\(open) after=\(String(describing: began.duration(to: .now)), privacy: .public)")
                // The page reconnects with a new wire, which finds the started chat.
                guard open else { await client.close(); return }
                reply(id, ["sessionId": session])
            } catch {
                self?.state.withLock { $0.starting = false }
                let refused = error as? AgentSessionRemoteError
                Self.logger.notice("remote chat start failed code=\(refused?.code ?? "other", privacy: .public) after=\(String(describing: began.duration(to: .now)), privacy: .public)")
                // An untrusted folder is the page's folder trust question (`trust.pending` and the
                // folder, as acpmux's own gate names it), answered here when the wire can.
                // A refusal's typed facts (an agent not signed in: its `reason` and `errorKind`) go
                // along, so the page names the cause and offers its sign-in (hq#11225).
                let question: [String: Any] = refused?.code == "agent_session.untrusted_folder" && self?.trust != nil
                    ? ["reason": "trust.pending", "cwd": refused?.folder ?? cwd ?? ""] : refused?.facts ?? [:]
                self?.fail(id, code: refused?.code ?? Self.unsupported, message: refused?.message ?? String(describing: error), data: question)
            }
        }
    }

    // MARK: Pages

    /// `_acpmux/watch` lists this session (an attach of one record gives its summary) and the
    /// chats it started on that machine (the daemon's `agent-session-children`, which only ever
    /// names this session's descendants; none from an older daemon), so the chat's Subagents
    /// summary shows them; `_acpmux/attach` subscribes (again: the daemon only pages);
    /// `_acpmux/events` pages.
    private func page(_ method: String, _ page: AgentSessionPage, client: any AgentSessionRemoteClient) async throws -> Data {
        if method == "_acpmux/events" {
            let events = try await client.events(page)
            if firstTokenIsOwed { tellFirstToken(in: (try? JSONSerialization.jsonObject(with: events)) as? [String: Any]) }
            return Self.withMore(events)
        }
        let result = try await client.attach(page) { [weak self] event in self?.pushed(event) }
        let object = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any] ?? [:]
        tellFirstToken(in: object)
        let summary = object["session"] as? [String: Any]
        if let resolved = summary?["sessionId"] as? String { state.withLock { $0.resolved = resolved } }
        if let summary { noteChat(summary) }
        guard method == "_acpmux/watch" else { return result }
        let listed = (try? await client.children()).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let children = (listed?["sessions"] as? [[String: Any]] ?? []).filter { child in
            (child["sessionId"] as? String).map { !names($0) } ?? false
        }
        noteLinks(children)
        var reply: [String: Any] = ["sessions": (summary.map { [$0] } ?? []) + children]
        // The session the tab is bound to on that machine now, by acpmux's id: the daemon attached
        // only the session its store records for this tab. The page may hold another name for it (a
        // tab that records a session name, or one rebound there since the page got its id), and
        // opens this one rather than calling the tab's chat missing (direct.ts `tabSession`).
        if let resolved = summary?["sessionId"] as? String, !resolved.isEmpty { reply["tabSessionId"] = resolved }
        return Self.json(reply)
    }

    /// The parents of the children the daemon listed or changed, for the sidebar's session tree
    /// and the Subagents rows' open (``RemoteAgentSessionLinks``). A wire with a host notes even an
    /// empty list, so that daemon has a map of its own (none of its sessions has a parent); a hostless
    /// wire notes into the hostless map, which only hostless lookups read. The tab's host and the
    /// daemon's store host are noted as aliases of one daemon, so the sidebar finds a parent tab under either.
    private func noteLinks(_ summaries: [[String: Any]]) {
        guard host != nil || !summaries.isEmpty, JSONSerialization.isValidJSONObject(summaries),
              let data = try? JSONSerialization.data(withJSONObject: summaries) else { return }
        // task-owner: one main-actor note of what the daemon answered; nothing waits on it
        let remoteHost = host, alias = linksAlias.flatMap { $0 != host ? $0 : nil }
        Task { @MainActor in
            let copy = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
            let links = RemoteAgentSessionLinks.shared
            links.note(copy, host: remoteHost)
            if let alias {
                links.note(copy, host: alias)
                if let remoteHost { links.noteAliases(remoteHost, alias) }
            }
        }
    }

    /// Hands this chat's own summary (the attach, then each change) to ``chatNoted`` on the main actor with the tab's host: the
    /// app notes the chat's names, so its tab and workspace take its title as a local chat's do (cmux#55668). A wire
    /// with no host or no ``chatNoted`` (tests, an old route) notes nothing.
    private func noteChat(_ summary: [String: Any]) {
        // A read-only view (a teammate's chat, observe mode) never names this Mac's tabs or workspaces.
        // Only its name fields, each capped, cross to the main actor: never its icon bytes or any other field.
        var names = Self.chatNames(summary)
        names[Self.wireKey] = wireToken
        guard let host, let chatNoted, !isReadOnly, JSONSerialization.isValidJSONObject(names),
              let data = try? JSONSerialization.data(withJSONObject: names) else { return }
        // A tab whose record holds another name of the chat (its session name) reads it under that name too, and a Cloud
        // machine's own tab names its chat under the daemon's store host (`registry:<id>`, ``linksAlias``), as its links are noted.
        let alias = state.withLock { $0.session }.flatMap { $0 != summary["sessionId"] as? String ? $0 : nil }
        let hosts = [host] + (linksAlias.flatMap { $0 != host ? [$0] : nil } ?? [])
        let note = state.withLock { state in
            state.noted &+= 1
            return state.noted
        }
        // The wire held weakly (its `Mutex` state cannot be captured by value): a closed wire's late note is dropped.
        let deliver: @Sendable () -> Void = { [weak self] in
            MainDelivery().run {
                guard let self, var summary = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                // Checked and recorded under one lock: a close after it detaches what this note writes (its detach is
                // delivered on the main actor after this), and a close before it drops this note.
                let sessions = [summary["sessionId"] as? String, alias].compactMap(\.self)
                let current = self.state.withLock { state in
                    guard state.noted == note else { return false }
                    for host in hosts { for session in sessions where !state.notedAt.contains(where: { $0.host == host && $0.session == session }) {
                        state.notedAt.append((host, session))
                    } }
                    return true
                }
                guard current else { return }
                for host in hosts { chatNoted(summary, host) }
                if let alias {
                    summary["sessionId"] = alias
                    for host in hosts { chatNoted(summary, host) }
                }
            }
        }
        guard let chatOwned else { return deliver() }
        // A Cloud VM names this Mac's tabs only while the Cloud API says it is the person's own (never a teammate's).
        Task { if await chatOwned() { deliver() } }
    }

    /// The fields of a chat summary its names are read from (`AgentTurnStateStore.remoteFields`), each string capped at
    /// 4096 characters and at most 8 former names: what ``noteChat(_:)`` hands on of another machine's summary.
    static func chatNames(_ summary: [String: Any]) -> [String: Any] {
        // By Unicode scalars: one `Character` may stack any number of combining marks.
        func capped(_ text: String) -> String { String(String.UnicodeScalarView(text.unicodeScalars.prefix(4096))) }
        var names: [String: Any] = [:]
        for key in ["sessionId", "title", "titleSource", "lastPrompt", "name", "harness", "family", "displayName"] {
            if let text = summary[key] as? String { names[key] = capped(text) }
        }
        // The turn state (`AgentTurnStateStore.remoteIndicators`): one short word and a flag, never anything else.
        if let indicator = summary["indicator"] as? String, indicator.utf8.count <= 16 { names["indicator"] = indicator }
        if let unread = summary["unread"] as? Bool { names["unread"] = unread }
        if let former = summary["formerNames"] as? [Any] {
            names["formerNames"] = former.suffix(8).compactMap { ($0 as? String).map(capped) }
        }
        return names
    }

    /// acpmux answers `hasMore`; the page's replay loop reads `more`, so both are set.
    private static func withMore(_ result: Data) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any],
              object["more"] == nil else { return result }
        object["more"] = object["hasMore"] ?? false
        return json(object)
    }

    /// What `_acpmux/watch` attaches with: the newest transcript record only.
    static let watchPage = AgentSessionPage(limit: 1, kinds: ["transcript"], listing: true)

    private static func page(_ params: [String: Any], method: String) -> AgentSessionPage {
        let number = { (key: String) -> UInt64? in (params[key] as? NSNumber)?.uint64Value }
        let kinds = (params["kinds"] as? [Any])?.compactMap { $0 as? String }
        if method == "_acpmux/watch" { return watchPage }
        return AgentSessionPage(afterSeq: number("afterSeq"), beforeSeq: number("beforeSeq"),
                                limit: (params["limit"] as? NSNumber)?.intValue, kinds: kinds,
                                maxBytes: (params["maxBytes"] as? NSNumber)?.intValue)
    }

    // MARK: Pushes

    /// One push from the attachment, sent on to the page. Not private: the milestone test pushes records as the daemon sends them.
    func pushed(_ event: AgentSessionRemoteEvent) {
        switch event {
        case .record(let data):
            guard let record = try? JSONSerialization.jsonObject(with: data) else { return }
            notify("_acpmux/event", record)
            if firstTokenIsOwed, Self.isFirstToken(record) { tell("first token") }
        case .permission(let data):
            guard let request = try? JSONSerialization.jsonObject(with: data) else { return }
            notify("_acpmux/permission_pending", request)
        case .changed(let data):
            guard let change = try? JSONSerialization.jsonObject(with: data) else { return }
            // A child's change (the daemon streams only this session's descendants): a new child
            // joins the chat's Subagents summary and the sidebar's tree.
            if let changed = change as? [String: Any], let session = changed["session"] as? [String: Any],
               let id = changed["sessionId"] as? String {
                // Noted under the session it was checked against, never the one its summary claims.
                if names(id) { var session = session; session["sessionId"] = id; noteChat(session) } else { noteLinks([session]) }
            }
            notify("_acpmux/session_changed", change)
        case .presence(let data):
            // Only this chat's set (the daemon streams no other's).
            guard let presence = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  names(presence["sessionId"]) else { return }
            notify("_acpmux/presence", presence)
        case .hostCall(let data):
            hostCalled(data)
        case .closed(let reason):
            Self.logger.info("remote agent attachment ended reason=\(reason, privacy: .public)")
            // The page reconnects (a fresh wire and daemon connection) and replays from the
            // newest seq it holds; this attachment's connection ends now.
            guard close(), let client = state.withLock({ $0.client }) else { return }
            // task-owner: ends the ended attachment's daemon connection; nothing waits on it
            Task { await client.close() }
            state.withLock { $0.onClose }?(1012, reason)
        }
    }

    // MARK: Host calls

    /// One call an agent in the chat made on its machine (cmux#66086): checked here against
    /// ``CloudCallerPolicy`` (the machine is never trusted), run on the chat's own place through
    /// ``hostCall``, and answered on the attachment. A read-only view, a machine that is not the
    /// person's own and a wire with no executor refuse every call.
    private func hostCalled(_ data: Data) {
        guard let call = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let callID = (call["callId"] as? NSNumber)?.uint64Value,
              let operation = call["operation"] as? String,
              let client = state.withLock({ $0.client }) else { return }
        let params = call["params"] as? [String: Any] ?? [:]
        let verdict: CloudCallerPolicy.Verdict = isReadOnly ? .deny(code: Self.readOnly, message: "a read-only view of a chat takes no calls from it")
            : CloudCallerPolicy().decide(operation: operation, params: params)
        let hostCall = hostCall, chatOwned = chatOwned
        // task-owner: one policy check, write and answer per call; its reply ends it
        Task {
            let answer: (result: Data?, code: String?, message: String?)
            switch verdict {
            case .deny(let code, let message):
                answer = (nil, code, message)
            case .allow(let action):
                if let chatOwned, await !chatOwned() {
                    answer = (nil, "cloud_policy.not_owner", "only a chat on the person's own Cloud machine may act on this Mac")
                } else if let hostCall {
                    do {
                        let result = try await hostCall(action)
                        answer = (Self.json(result), nil, nil)
                    } catch let error as AgentSessionRemoteError {
                        answer = (nil, error.code, error.message)
                    } catch {
                        answer = (nil, "cloud_policy.failed", String(describing: error))
                    }
                } else {
                    answer = (nil, "cloud_policy.unavailable", "this cmux app takes no calls from chats on that machine")
                }
            }
            Self.logger.info("cloud chat call operation=\(operation, privacy: .public) answered=\(answer.code ?? "ok", privacy: .public)")
            try? await client.hostReply(callID: callID, result: answer.result, errorCode: answer.code, errorMessage: answer.message)
        }
    }

    // MARK: Helpers

    /// Marks the wire closed; false when it already was. A wire that noted its chat tells the store it detached, so a
    /// Cloud chat's turn state never outlives the last live wire (a dropped link leaves no spinner); a late note is dropped.
    private func close() -> Bool {
        let notedAt: [(host: String, session: String)]? = state.withLock { state in
            guard !state.closed else { return nil }
            state.closed = true
            state.noted &+= 1
            defer { state.notedAt = [] }
            return state.notedAt
        }
        guard let notedAt else { return false }
        if let chatNoted, !notedAt.isEmpty {
            let token = wireToken
            MainDelivery().run {
                for (host, session) in notedAt {
                    chatNoted([Self.wireKey: token, Self.detachedKey: true, "sessionId": session], host)
                }
            }
        }
        return true
    }

    /// True when `value` names this chat's session (the tab's, or acpmux's id for it).
    private func names(_ value: Any?) -> Bool {
        guard let name = value as? String else { return false }
        return state.withLock { state in state.session != nil && (name == state.session || name == state.resolved) }
    }

    /// Legacy text-only prompts. Metadata-bearing text uses content so pasted chips keep it.
    static func text(_ value: Any?) -> String? {
        guard let blocks = value as? [[String: Any]], !blocks.isEmpty else { return nil }
        var parts: [String] = []
        for block in blocks {
            guard Set(block.keys) == ["type", "text"], block["type"] as? String == "text",
                  let text = block["text"] as? String else { return nil }
            parts.append(text)
        }
        return parts.joined(separator: "\n\n")
    }

    /// With `afterEarlierPicks`, the call starts once the pick sent before it has answered.
    private func run(_ id: String?, afterEarlierPicks: Bool = false,
                     _ work: @escaping @Sendable (any AgentSessionRemoteClient) async throws -> Data) {
        // A new chat before its first send has no attachment: nothing to page, cancel or detach.
        guard let client = state.withLock({ $0.client }) else {
            return reply(id, [:])
        }
        guard afterEarlierPicks else {
            // task-owner: one daemon call per page request; its reply ends it
            Task { [weak self] in await self?.answer(id, client, work) }
            return
        }
        state.withLock { state in
            let earlier = state.lastPick
            // task-owner: one daemon call per pick, after the one before it; its reply ends it
            state.lastPick = Task { [weak self] in
                await earlier?.value
                await self?.answer(id, client, work)
            }
        }
    }

    private func answer(_ id: String?, _ client: any AgentSessionRemoteClient,
                        _ work: @Sendable (any AgentSessionRemoteClient) async throws -> Data) async {
        do {
            let result = try await work(client)
            emit(id.map { #"{"jsonrpc":"2.0","id":\#($0),"result":"# + String(decoding: result, as: UTF8.self) + "}" })
        } catch let error as AgentSessionRemoteError {
            fail(id, code: error.code, message: error.message)
        } catch {
            fail(id, code: Self.unsupported, message: String(describing: error))
        }
    }

    private func refuse(_ id: String?, _ method: String) {
        fail(id, code: Self.unsupported, message: "\(method) is not available for a chat on another machine")
    }

    /// The remote media reader takes a path, not a URL decoration. Keep the extension check at
    /// this boundary because the page's `image.load` request is untrusted.
    private static func remoteImagePath(_ text: String) -> String? {
        guard AgentPaneReplyPaths.isImagePath(text) else { return nil }
        if text.lowercased().hasPrefix("file://"), let url = URL(string: text), url.isFileURL {
            let host = url.host(percentEncoded: false) ?? ""
            guard host.isEmpty || host == "localhost" else { return nil }
            return url.path(percentEncoded: false)
        }
        return text.split(maxSplits: 1, whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init)
    }

    private func refuseReadOnly(_ id: String?, _ method: String) {
        fail(id, code: Self.readOnly, message: "\(method) is not available on a read-only agent session")
    }

    private var isReadOnly: Bool {
        state.withLock { $0.client?.isReadOnly ?? false }
    }

    private func fail(_ id: String?, code: String, message: String, data: [String: Any] = [:]) {
        guard let id else { return }
        let error: [String: Any] = ["code": Self.unsupportedCode, "message": message, "data": data.merging(["code": code]) { $1 }]
        emit(#"{"jsonrpc":"2.0","id":\#(id),"error":"# + String(decoding: Self.json(error), as: UTF8.self) + "}")
    }

    /// The `initialize` answer: always `origin: "remote"`; `ownerCloud` only on the person's own Cloud VM;
    /// the `agent_login` feature where that machine's daemon relays the chat's own sign-in, and
    /// `agent_login_machine` where a chat with no session yet signs its agent in on its machine.
    static func initialized(extensions: [String], ownerCloud: Bool, login: Bool = false, side: Bool = false,
                            fork: Bool = false, machineLogin: Bool = false) -> [String: Any] {
        var acpmux: [String: Any] = ["origin": "remote", "extensions": extensions]
        if ownerCloud { acpmux["ownerCloud"] = true }
        // Fork from here: the page asks `acp.session.fork` only where it is listed (operations.ts).
        if fork { acpmux["operations"] = [forkMethod] }
        // A feature, not `capabilities`: a remote chat names no acpmux capability list, and the page
        // reads an absent list as "try the method" (turnRetry.ts).
        // `btw_inline`: the page asks `/btw` here, inline (`_acpmux/btw`), not through the host.
        var features: [String] = (login ? ["agent_login"] : []) + ["btw_inline"] + (side ? ["side_chat"] : [])
        if machineLogin { features.append("agent_login_machine") }
        acpmux["features"] = features
        return ["protocolVersion": 1, "agentCapabilities": [String: Any](), "_meta": ["acpmux": acpmux]]
    }

    private func reply(_ id: String?, _ result: [String: Any]) {
        emit(id.map { #"{"jsonrpc":"2.0","id":\#($0),"result":"# + String(decoding: Self.json(result), as: UTF8.self) + "}" })
    }

    private func notify(_ method: String, _ params: Any) {
        emit(String(decoding: Self.json(["jsonrpc": "2.0", "method": method, "params": params]), as: UTF8.self))
    }

    private func emit(_ text: String?) {
        guard let text else { return }
        let onFrame = state.withLock { $0.closed ? nil : $0.onFrame }
        onFrame?(text)
    }

    /// Tells ``milestone`` `step` once.
    func tell(_ step: String) {
        guard let milestone, state.withLock({ $0.told.insert(step).inserted }) else { return }
        milestone(step)
    }

    /// Whether a timeline still waits for this chat's first token: a wire with one to tell, open, that has not told it.
    /// The records are read for it only while this holds.
    private var firstTokenIsOwed: Bool {
        milestone != nil && state.withLock { !$0.closed && !$0.told.contains("first token") }
    }

    /// Tells the first token when it reached the page in a page of records (an attach's first page, or the replay
    /// after an attachment that dropped) instead of as a push.
    func tellFirstToken(in page: [String: Any]?) {
        guard firstTokenIsOwed, let events = page?["events"] as? [Any], events.contains(where: Self.isFirstToken) else { return }
        tell("first token")
    }

    /// An agent's text or thinking on its way to the page: the model's first token (the person's own words echoed back
    /// are a `user_message_chunk`, never this; only a new chat's wire has a timeline to tell, so no older turn's text
    /// is read). Read from the record's `kind`, as the page reads it, never from the frame's text: the frame is written
    /// with `session\/update`, its slash escaped.
    static func isFirstToken(_ record: Any) -> Bool {
        guard let kind = (record as? [String: Any])?["kind"] as? String else { return false }
        return kind == "agent_message_chunk" || kind == "agent_thought_chunk"
    }

    /// A JSON-RPC id as its JSON text (number or string), so the reply carries the same id.
    private static func idText(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value]) else { return nil }
        return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
    }

    static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }
}

/// A refused daemon call: its stable `error_code` (`agent_session.*`) and text.
public nonisolated struct AgentSessionRemoteError: Error, Sendable, Equatable {
    public var code: String
    public var message: String
    /// The folder a refused start named (`agent_session.untrusted_folder`).
    public var folder: String?
    /// A refused start's typed facts for the page's `data` (`agent_session.sign_in_required`'s
    /// `reason` and `errorKind`, hq#11225), never words.
    public var facts: [String: String]

    public init(code: String, message: String, folder: String? = nil, facts: [String: String] = [:]) {
        self.code = code
        self.message = message
        self.folder = folder
        self.facts = facts
    }
}

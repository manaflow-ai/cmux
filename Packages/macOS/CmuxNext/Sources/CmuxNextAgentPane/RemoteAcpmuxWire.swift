public import Foundation
import CCmuxAcpmuxRemoteWireFFI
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
        /// The session's daemon attachment; nil until a new chat's start answered.
        var client: (any AgentSessionRemoteClient)?
        var surface: UInt64?
        /// The newest chat note delivered: an older note whose owner check answered later is dropped.
        var delivered: UInt64 = 0
        var closed = false
    }

    /// The token of this wire on each note (`AgentTurnStateStore.wireKey`): the store holds a Cloud chat's turn state
    /// while some wire that noted it is attached.
    public static let wireKey = "cmuxWire"
    /// A note that this wire detached (`AgentTurnStateStore.detachedKey`), sent once when it closes.
    public static let detachedKey = "cmuxDetached"
    private let wireToken = UUID().uuidString

    /// A new chat's first prompt out (`prompt`), its start answered (`start`) and its agent's first text
    /// (`first token`), each told once: a Cloud send's timeline to the first token (CmuxNextCloud
    /// `CloudSendTimeline`, cmux#45953). Names only.
    public typealias Milestone = @Sendable (_ step: String) -> Void

    /// New side chat and `/side [prompt]` of this chat (direct.ts `sideChatOnMachine`).
    public static let sideChatMethod = "_acpmux/side_chat"
    /// Fork from here and Fork Conversation (direct.ts `fork`), served where `initialize` listed it.
    public static let forkMethod = "acp.session.fork"

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.remote")
    private let start: Start?
    private let trust: Trust?
    private let ownerCloud: OwnerCloud?
    private let machineLogin: MachineLogin?
    private let claudeSignedIn: (@Sendable () async -> Void)?
    private let cloudRepositoryRequest: CloudRepository?
    private let cloudRepositoryStart: CloudRepositoryStart?
    private let chatNoted: ChatNoted?
    private let chatOwned: ChatOwned?
    private let hostCall: HostCall?
    private let milestone: Milestone?
    /// What a prompt waits for before it goes out: a Cloud chat's credential restore (nil: prompts go at once).
    private let beforePrompt: (@Sendable () async -> Void)?
    /// The Rust wire (cmux-acpmux-remote-wire): every page frame, daemon push and answer goes through it, and
    /// this class runs the effects it asks for. Null only when its config was refused (never: built here).
    // crash-allow: every call on it is made while `state`'s lock is held.
    nonisolated(unsafe) private let wire: OpaquePointer?
    private let state: Mutex<State>

    /// The wire of the chat `session` (its store record), through `client`.
    public init(client: any AgentSessionRemoteClient, session: String, host: String? = nil, linksAlias: String? = nil,
                trust: Trust? = nil, ownerCloud: OwnerCloud? = nil, cloudRepository: CloudRepository? = nil,
                cloudRepositoryStart: CloudRepositoryStart? = nil, servesLogin: Bool = false, servesSide: Bool = false,
                servesFork: Bool = false, knownCapabilities: Bool = false, machineSignIn: Bool = true,
                claudeSignedIn: (@Sendable () async -> Void)? = nil, chatNoted: ChatNoted? = nil, chatOwned: ChatOwned? = nil,
                hostCall: HostCall? = nil, beforePrompt: (@Sendable () async -> Void)? = nil) {
        (start, milestone, machineLogin) = (nil, nil, nil)
        (self.beforePrompt, self.chatNoted, self.chatOwned, self.hostCall) = (beforePrompt, chatNoted, chatOwned, hostCall)
        (self.claudeSignedIn, self.trust, self.ownerCloud) = (claudeSignedIn, trust, ownerCloud)
        (cloudRepositoryRequest, self.cloudRepositoryStart) = (cloudRepository, cloudRepositoryStart)
        wire = Self.makeWire([
            "session": session, "read_only": client.isReadOnly, "host": host, "links_alias": linksAlias,
            "trust": trust != nil, "owner_cloud": ownerCloud != nil, "serves_login": servesLogin, "serves_side": servesSide,
            "serves_fork": servesFork, "known_capabilities": knownCapabilities, "machine_sign_in": machineSignIn,
            "notes_chat": chatNoted != nil,
        ])
        // carve-out: the wire's callbacks are synchronous (AcpmuxPaneWire), so its state is a Mutex, not an actor.
        state = Mutex(State(client: client))
    }

    /// The wire of a new chat that has no session yet: the page's first `session/new` runs `start`.
    public init(start: @escaping Start, host: String? = nil, linksAlias: String? = nil, trust: Trust? = nil,
                ownerCloud: OwnerCloud? = nil, cloudRepository: CloudRepository? = nil,
                cloudRepositoryStart: CloudRepositoryStart? = nil, servesLogin: Bool = false, servesSide: Bool = false,
                servesFork: Bool = false, machineSignIn: Bool = true, machineLogin: MachineLogin? = nil,
                claudeSignedIn: (@Sendable () async -> Void)? = nil, milestone: Milestone? = nil,
                chatNoted: ChatNoted? = nil, chatOwned: ChatOwned? = nil, hostCall: HostCall? = nil) {
        (self.start, self.milestone, beforePrompt) = (start, milestone, nil)
        self.machineLogin = machineSignIn ? machineLogin : nil
        (self.chatNoted, self.chatOwned, self.hostCall) = (chatNoted, chatOwned, hostCall)
        (self.claudeSignedIn, self.trust, self.ownerCloud) = (claudeSignedIn, trust, ownerCloud)
        (cloudRepositoryRequest, self.cloudRepositoryStart) = (cloudRepository, cloudRepositoryStart)
        wire = Self.makeWire([
            "host": host, "links_alias": linksAlias, "trust": trust != nil, "owner_cloud": ownerCloud != nil,
            "start": true, "milestone": milestone != nil, "serves_login": servesLogin, "serves_side": servesSide,
            "serves_fork": servesFork, "machine_sign_in": machineSignIn, "machine_login": machineLogin != nil,
            "notes_chat": chatNoted != nil,
        ])
        // carve-out: the wire's callbacks are synchronous (AcpmuxPaneWire), so its state is a Mutex, not an actor.
        state = Mutex(State())
    }

    // A wire released without a close (its page went away) still detaches from the chats it noted.
    deinit {
        guard let wire else { return }
        let effects = Self.effects(cmux_acpmux_remote_wire_cancel(wire))
        cmux_acpmux_remote_wire_free(wire)
        guard let chatNoted else { return }
        let token = wireToken
        for effect in effects where effect["effect"] as? String == "detach_chats" {
            let notes = (effect["notes"] as? [[String: Any]] ?? []).compactMap { note in
                (note["host"] as? String).flatMap { host in (note["session"] as? String).map { (host, $0) } }
            }
            MainDelivery().run {
                for (host, session) in notes { chatNoted([Self.wireKey: token, Self.detachedKey: true, "sessionId": session], host) }
            }
        }
    }

    public func open(onFrame: @escaping @Sendable (String) -> Void,
                     onClose: @escaping @Sendable (Int, String) -> Void) async throws {
        state.withLock { state in
            state.onFrame = onFrame
            state.onClose = onClose
        }
    }

    public func send(_ text: String, completion: @escaping @Sendable (Bool) -> Void) {
        let answer = state.withLock { state -> String? in
            guard let wire, !state.closed else { return nil }
            return Self.taken(text.withCString { cmux_acpmux_remote_wire_frame(wire, $0) })
        }
        guard let step = Self.parsed(answer) as? [String: Any], step["accepted"] as? Bool == true else { return completion(false) }
        completion(true)
        run(step["effects"] as? [[String: Any]] ?? [])
    }

    public func cancel(code: Int, reason: String) {
        run(input { cmux_acpmux_remote_wire_cancel($0) })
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

    public func cloudRepository(method: String, params: [String: any Sendable], timeout: Duration?) async throws -> Data {
        if let cloudRepositoryRequest {
            return try await cloudRepositoryRequest(method, params, timeout)
        }
        guard let cloudRepositoryStart, let surface = state.withLock({ $0.surface }) else {
            throw AgentSessionRemoteError(code: Self.unsupported, message: "the remote chat has no Cloud repository route")
        }
        return try await cloudRepositoryStart(surface, method, params, timeout)
    }

    /// One push from the attachment, handed to the Rust wire. Not private: tests push records as the daemon sends them.
    func pushed(_ event: AgentSessionRemoteEvent) {
        let text = { (data: Data) in String(decoding: data, as: UTF8.self) }
        let push: [String: Any] = switch event {
        case .record(let data): ["kind": "record", "data": text(data)]
        case .permission(let data): ["kind": "permission", "data": text(data)]
        case .changed(let data): ["kind": "changed", "data": text(data)]
        case .presence(let data): ["kind": "presence", "data": text(data)]
        case .hostCall(let data): ["kind": "host_call", "data": text(data)]
        case .closed(let reason): ["kind": "closed", "reason": reason]
        }
        if case .closed(let reason) = event {
            Self.logger.info("remote agent attachment ended reason=\(reason, privacy: .public)")
        }
        let json = String(decoding: Self.json(push), as: UTF8.self)
        run(self.input { wire in json.withCString { cmux_acpmux_remote_wire_event(wire, $0) } })
    }

    // MARK: Effects

    /// Runs the Rust wire's effects in order; one that waits (a child note, the sign-in tell) holds the rest until it ends.
    private func run(_ effects: [[String: Any]]) {
        var rest = effects[...]
        while let effect = rest.popFirst() {
            if let waits = perform(effect) {
                let after = Array(rest)
                // task-owner: the effects after a waiting one run once it ended; nothing else waits on them
                Task { [weak self] in
                    await waits()
                    self?.run(after)
                }
                return
            }
        }
    }

    /// One effect; what the effects after it wait for, when they must.
    private func perform(_ effect: [String: Any]) -> (@Sendable () async -> Void)? {
        let task = (effect["task"] as? NSNumber)?.uint64Value ?? 0
        let text = { (key: String) in effect[key] as? String }
        switch effect["effect"] as? String {
        case "emit":
            guard let frame = text("frame") else { break }
            state.withLock { $0.closed ? nil : $0.onFrame }?(frame)
        case "call":
            guard let client = state.withLock({ $0.client }), let verb = text("verb") else { break }
            let args = (effect["args"] as? [String: Any]).map(Self.json) ?? Data("{}".utf8)
            let pushed: @Sendable (AgentSessionRemoteEvent) -> Void = { [weak self] in self?.pushed($0) }
            answer(task) { [beforePrompt] in
                if verb == "prompt", let beforePrompt { await CloudCredentialPromptGate.bounded(beforePrompt) }
                return try await Self.call(client, verb, args, pushed: pushed)
            }
        case "probe":
            let flag = { (key: String) in effect[key] as? Bool == true }
            let (owner, login, side, fork) = (flag("owner_cloud"), flag("login"), flag("side"), flag("fork"))
            let client = state.withLock { $0.client }, ownerCloud = ownerCloud
            answer(task) {
                var probed: [String: Any] = ["owned": owner ? await ownerCloud?() ?? false : false]
                if let client {
                    if login { probed["login"] = await client.servesLogin() }
                    if side { probed["side"] = await client.servesSide() }
                    if fork { probed["fork"] = await client.servesFork() }
                }
                return Self.json(probed)
            }
        case "start":
            guard let start else { break }
            let (cwd, harness, model) = (text("cwd"), text("harness"), text("model"))
            answer(task) { [weak self] in
                let (client, session, surface) = try await start(cwd, harness, model)
                guard let self else { await client.close(); throw CancellationError() }
                self.state.withLock { ($0.client, $0.surface) = (client, surface) }
                return Self.json(["session": session, "surface": surface, "read_only": client.isReadOnly])
            }
        case "trust":
            guard let trust, let cwd = text("cwd") else { break }
            let (level, home) = (text("level"), effect["home_chosen"] as? Bool == true)
            answer(task) { try await trust(cwd, level, home) }
        case "machine_login":
            guard let machineLogin, let op = text("op") else { break }
            let fields = effect["fields"] as? [String: String] ?? [:]
            answer(task) { try await machineLogin(op, fields) }
        case "decode_image":
            let data = text("data")
            answer(task) {
                guard let bytes = data.flatMap({ Data(base64Encoded: $0) }),
                      case .success(let source) = await AgentPaneReplyImages.remote(bytes) else {
                    throw AgentSessionRemoteError(code: Self.unsupported, message: "the remote image could not be decoded")
                }
                return Self.json(AgentPaneReply.success(["src": source]))
            }
        case "note_links":
            guard let summaries = effect["summaries"] as? [[String: Any]],
                  let data = try? JSONSerialization.data(withJSONObject: summaries) else { break }
            let (host, alias) = (text("host"), text("alias"))
            // task-owner: one main-actor note of what the daemon answered; nothing waits on it
            Task { @MainActor in
                let copy = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
                let links = RemoteAgentSessionLinks.shared
                links.note(copy, host: host)
                if let alias {
                    links.note(copy, host: alias)
                    if let host { links.noteAliases(host, alias) }
                }
            }
        case "note_side":
            guard let side = text("side"), let parent = text("parent") else { break }
            let hosts = (effect["hosts"] as? [Any] ?? []).map { $0 as? String }
            // The daemon's answer, never the page's: noted before the page asks the host to open it.
            return { @MainActor in
                for host in hosts { RemoteAgentSessionLinks.shared.noteFork(side, parent: parent, host: host) }
            }
        case "note_chat":
            noteChat(effect)
        case "detach_chats":
            state.withLock { $0.closed = true }
            guard let chatNoted, let notes = effect["notes"] as? [[String: String]] else { break }
            let token = wireToken
            MainDelivery().run {
                for note in notes {
                    guard let host = note["host"], let session = note["session"] else { continue }
                    chatNoted([Self.wireKey: token, Self.detachedKey: true, "sessionId": session], host)
                }
            }
        case "host_call":
            hostCalled(effect)
        case "host_reply":
            guard let client = state.withLock({ $0.client }), let id = (effect["call_id"] as? NSNumber)?.uint64Value else { break }
            let (code, message) = (text("code"), text("message"))
            // task-owner: one refusal answered on the attachment; nothing waits on it
            Task { try? await client.hostReply(callID: id, result: nil, errorCode: code, errorMessage: message) }
        case "claude_signed_in":
            if let claudeSignedIn { return claudeSignedIn }
        case "tell":
            if let step = text("step") { milestone?(step) }
        case "close_client":
            let client = state.withLock { state in
                state.closed = true
                return state.client
            }
            // task-owner: ends the daemon attachment once; nothing waits on it
            if let client { Task { await client.close() } }
        case "close_page":
            let code = (effect["code"] as? NSNumber)?.intValue ?? 1012
            state.withLock { $0.onClose }?(code, text("reason") ?? "")
        default:
            break
        }
        return nil
    }

    /// Runs `work` and hands its answer (or its refusal) back to the Rust wire as task `task`.
    private func answer(_ task: UInt64, _ work: @escaping @Sendable () async throws -> Data) {
        // task-owner: one daemon call, probe or start per task; the wire's answer ends it
        Task { [weak self] in
            let ok: Bool, body: Data
            do {
                (ok, body) = (true, try await work())
            } catch {
                let refused = error as? AgentSessionRemoteError
                var failure: [String: Any] = ["code": refused?.code ?? Self.unsupported,
                                              "message": refused?.message ?? String(describing: error)]
                if let refused { failure["facts"] = refused.facts }
                if let folder = refused?.folder { failure["folder"] = folder }
                (ok, body) = (false, Self.json(failure))
            }
            guard let self else { return }
            let text = String(decoding: body, as: UTF8.self)
            run(input { wire in text.withCString { cmux_acpmux_remote_wire_done(wire, task, ok, $0) } })
        }
    }

    /// One verb of the chat's daemon client, its arguments as the Rust wire named them.
    private static func call(_ client: any AgentSessionRemoteClient, _ verb: String, _ args: Data,
                             pushed: @escaping @Sendable (AgentSessionRemoteEvent) -> Void) async throws -> Data {
        let a = (try? JSONSerialization.jsonObject(with: args)) as? [String: Any] ?? [:]
        let s = { (key: String) in a[key] as? String }
        let n = { (key: String) in (a[key] as? NSNumber)?.intValue }
        let empty = Data("{}".utf8)
        switch verb {
        case "cancel": try await client.cancel(); return empty
        case "detach": await client.detach(); return empty
        case "typing": try await client.typing(a["on"] as? Bool == true); return empty
        case "view":
            try await client.view(a["visible"] as? Bool == true, attending: a["attending"] as? Bool,
                                  seenSeq: (a["seen_seq"] as? NSNumber)?.uint64Value)
            return empty
        case "attach": return try await client.attach(page(a["page"])) { pushed($0) }
        case "events": return try await client.events(page(a["page"]))
        case "children": return try await client.children()
        case "prompt":
            let (id, steer) = (s("id") ?? UUID().uuidString.lowercased(), a["steer"] as? Bool == true)
            if let text = s("text") { return try await client.prompt(id: id, text: text, steer: steer) }
            return try await client.prompt(id: id, content: Data((s("content") ?? "[]").utf8), steer: steer)
        case "queue_decline": return try await client.queueDecline(promptID: s("prompt_id") ?? "")
        case "queue_approve":
            return try await client.queueApprove(promptID: s("prompt_id") ?? "", turnID: s("turn_id") ?? "",
                                                 revision: (a["revision"] as? NSNumber)?.uint64Value ?? 0)
        case "media": return try await client.media(path: s("path") ?? "")
        case "set_model": return try await client.setModel(s("model_id") ?? "")
        case "set_mode": return try await client.setMode(s("mode_id") ?? "")
        case "set_config": return try await client.setConfig(id: s("id") ?? "", value: s("value") ?? "")
        case "context": return try await client.context()
        case "context_override": return try await client.setContextOverride(scope: s("scope") ?? "", text: s("text"), partId: s("part_id"))
        case "login": return try await client.login(s("op") ?? "", a["fields"] as? [String: String] ?? [:])
        case "btw": return try await client.btw(s("question") ?? "")
        case "side":
            return try await client.side(throughSeq: n("through_seq"), prompt: s("prompt"),
                                         promptID: s("prompt_id") ?? UUID().uuidString.lowercased())
        case "fork": return try await client.fork(throughSeq: n("through_seq"))
        case "permission":
            try await client.permission(id: s("id") ?? "", option: s("option") ?? "", answers: s("answers").map { Data($0.utf8) },
                                        annotations: s("annotations").map { Data($0.utf8) },
                                        decisionNonce: s("decision_nonce"), personDecision: s("person_decision"))
            return empty
        default:
            throw AgentSessionRemoteError(code: unsupported, message: "\(verb) is not a daemon call")
        }
    }

    private static func page(_ value: Any?) -> AgentSessionPage {
        let page = value as? [String: Any] ?? [:]
        let number = { (key: String) in page[key] as? NSNumber }
        return AgentSessionPage(afterSeq: number("after_seq")?.uint64Value, beforeSeq: number("before_seq")?.uint64Value,
                                limit: number("limit")?.intValue, kinds: page["kinds"] as? [String],
                                maxBytes: number("max_bytes")?.intValue, listing: page["listing"] as? Bool == true)
    }

    /// Hands this chat's names to ``chatNoted`` on the main actor under each host the wire named (and again under the
    /// tab's other name for it), with this wire's token; a Cloud VM's only while the Cloud API says it is the person's own.
    private func noteChat(_ effect: [String: Any]) {
        guard let chatNoted, var summary = effect["summary"] as? [String: Any],
              let note = (effect["note"] as? NSNumber)?.uint64Value else { return }
        summary[Self.wireKey] = wireToken
        let hosts = effect["hosts"] as? [String] ?? [], alias = effect["alias"] as? String
        guard let data = try? JSONSerialization.data(withJSONObject: summary) else { return }
        let deliver: @Sendable () -> Void = { [weak self] in
            MainDelivery().run {
                guard let self, var summary = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                let current = self.state.withLock { state in
                    guard !state.closed, note > state.delivered else { return false }
                    state.delivered = note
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
        // task-owner: one owner read per note; a later note supersedes it
        Task { if await chatOwned() { deliver() } }
    }

    /// One call an agent in the chat made on its machine (cmux#66086): checked here against ``CloudCallerPolicy``
    /// (the machine is never trusted), run on the chat's own place through ``hostCall``, and answered on the attachment.
    private func hostCalled(_ effect: [String: Any]) {
        guard let callID = (effect["call_id"] as? NSNumber)?.uint64Value, let operation = effect["operation"] as? String,
              let client = state.withLock({ $0.client }) else { return }
        let verdict = CloudCallerPolicy().decide(operation: operation, params: effect["params"] as? [String: Any] ?? [:])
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
                        answer = (Self.json(try await hostCall(action)), nil, nil)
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

    // MARK: Rust wire

    private static func makeWire(_ config: [String: Any?]) -> OpaquePointer? {
        let text = String(decoding: json(config.compactMapValues { $0 }), as: UTF8.self)
        return text.withCString { cmux_acpmux_remote_wire_new($0) }
    }

    /// One input to the Rust wire under the lock: its effects.
    private func input(_ body: (OpaquePointer) -> UnsafeMutablePointer<CChar>?) -> [[String: Any]] {
        let text = state.withLock { _ in wire.flatMap { Self.taken(body($0)) } }
        return Self.parsed(text) as? [[String: Any]] ?? []
    }

    private static func effects(_ raw: UnsafeMutablePointer<CChar>?) -> [[String: Any]] {
        parsed(taken(raw)) as? [[String: Any]] ?? []
    }

    /// The Rust wire's text, copied and freed.
    private static func taken(_ raw: UnsafeMutablePointer<CChar>?) -> String? {
        guard let raw else { return nil }
        defer { cmux_acpmux_remote_wire_string_free(raw) }
        return String(cString: raw)
    }

    private static func parsed(_ text: String?) -> Any? {
        text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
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

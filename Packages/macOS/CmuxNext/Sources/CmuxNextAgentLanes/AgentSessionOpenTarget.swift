public import CmuxNextActions
public import CmuxNextAgentActivity
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextHomeEngine
import Foundation

/// Why `agent.openSessionTab` / `agent.openSessionWorkspace` open no tab for the `session` they were
/// given; its description is the refusal the caller reads (the App throws it as an `ActionFailure`).
public struct AgentSessionOpenRefusal: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }

    /// More than one live chat here goes by `session` (its name or harness session id).
    public static func ambiguousLocal(_ session: String) -> Self {
        Self(description: String(format: String(localized: "handlers.misc.failed.ambiguousLocalSession",
                                                 defaultValue: "More than one chat here is named %@. Name it by its session id.", bundle: .localizedModule), session))
    }

    /// `peer` is a host this Mac mirrors, but no live chat of it is named `session`.
    public static func noPeerSession(_ session: String, _ peer: String) -> Self {
        Self(description: String(format: String(localized: "handlers.misc.failed.noPeerSession",
                                                 defaultValue: "%1$@ has no running chat named %2$@.", bundle: .localizedModule), peer, session))
    }

    /// More than one live chat of `peer` has the name `session`.
    public static func ambiguousPeerSession(_ session: String, _ peer: String) -> Self {
        Self(description: String(format: String(localized: "handlers.misc.failed.ambiguousPeerSession",
                                                 defaultValue: "%1$@ has more than one chat named %2$@. Name it by its session id.", bundle: .localizedModule),
                                 peer, session))
    }

    /// `session` is live on more than one machine (`hosts`, sorted): the caller names one.
    public static func ambiguousHosts(_ session: String, _ hosts: [String]) -> Self {
        Self(description: String(format: String(localized: "handlers.misc.failed.ambiguousSessionHosts",
                                                 defaultValue: "%1$@ runs on more than one machine (%2$@). Choose one with --host, or name it as HOST/%1$@.",
                                                 bundle: .localizedModule),
                                 session, hosts.joined(separator: ", ")))
    }

    /// `host` is no machine this Mac mirrors; `peers` (sorted) are the ones it does.
    public static func unknownHost(_ host: String, _ peers: [String]) -> Self {
        if peers.isEmpty {
            return Self(description: String(format: String(localized: "handlers.misc.failed.unknownSessionHost",
                                                            defaultValue: "%@ is not a machine this Mac mirrors.", bundle: .localizedModule), host))
        }
        return Self(description: String(format: String(localized: "handlers.misc.failed.unknownSessionHostChoose",
                                                        defaultValue: "%1$@ is not a machine this Mac mirrors. Choose one of: %2$@.", bundle: .localizedModule),
                                        host, peers.joined(separator: ", ")))
    }
}

extension AgentLaneStore {
    /// acpmux's id of the chat `session` names on this Mac (``AgentLocalSession``), so a tab never
    /// records a chat's name or its harness's session id, which the chat pane cannot find
    /// ("Reconnecting…" forever, Leo 2026-11-05). Only for this Mac's own chats (`host` absent or
    /// `localHost`) and only once the lane watch has every session (``live``); otherwise `session`
    /// as given. `agent.openSessionWorkspace` opens this.
    public func localSessionID(_ session: String, host: String?, localHost: String?) throws(AgentSessionOpenRefusal) -> String {
        guard host == nil || host == localHost, live else { return session }
        switch lanes.values.localSession(session) {
        case .session(let id): return id
        case .asGiven: return session
        case .ambiguous: throw AgentSessionOpenRefusal.ambiguousLocal(session)
        }
    }

    /// Reads the arguments of a tab-open action and resolves its chat before the app changes focus.
    public func tabSession(for invocation: ActionInvocation, localHost: String?, chiefHost: String? = nil, peers: [String] = [],
                           localNames: [String] = [], sessionRequired: @autoclosure () -> String) throws(AgentSessionOpenRefusal) -> (session: String, host: String?) {
        let session = (invocation["session"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !session.isEmpty else { throw AgentSessionOpenRefusal(description: sessionRequired()) }
        let host = invocation["host"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        return try tabSession(session, host: host, localHost: localHost, chiefHost: chiefHost, peers: peers, localNames: localNames)
    }

    /// The session and host `agent.openSessionTab` and `agent.openSessionWorkspace` (`cmux agent open-tab`, `cmux agent
    /// open`) bind, decided by Rust (cmux-app-workspace-creation `session_target`, op `workspace_creation_session_target`)
    /// before anything is made, so a refusal makes no workspace. Leo, 2026-12-08: "have me be able to see whichever
    /// sessions are runnign what, evne if they're remote. our app should bea ble to handle the views". A peer's name in
    /// `host` (`--host <machine>`) or a `host/id` id opens that machine's chat as a remote chat (the session this Mac's
    /// acpmux mirrors; RFD 0074, one session, many views); a chat that moved opens its live copy; an id live on more than
    /// one machine is refused with the machines; a host that is no peer is refused naming the peers (`peers`: the acpmux
    /// peers this Mac mirrors, Settings > Devices' list, so a peer with no live chat is a choice too). A host in
    /// `localNames` (this Mac's own machine names: `cmux agent open --host <this Mac>` run on it) opens here. With no
    /// answer from the library, ``swiftTabSession(_:host:localHost:localNames:)`` decides as before.
    public func tabSession(_ session: String, host: String?, localHost: String?, chiefHost: String? = nil, peers: [String] = [],
                           localNames: [String] = []) throws(AgentSessionOpenRefusal) -> (session: String, host: String?) {
        let facts = SessionTargetFacts(session: session, host: host, localHost: localHost, chiefHost: chiefHost, lanesLive: live,
                                       lanes: factLanes(), peers: peers, localNames: localNames)
        guard let reply = Self.sessionTarget(facts) else {
            return try swiftTabSession(session, host: host, localHost: localHost, localNames: localNames)
        }
        return try reply.binding()
    }

    /// This Mac's own machine names (its kernel host name, its local host name and `shown`, the name it shows other
    /// Macs), which a `cmux agent open --host` run on it may name. Read without DNS (``MacName``).
    public nonisolated static func ownMachineNames(shown: String?) -> [String] {
        let mac = MacName()
        return Array(Set([mac.kernelHostName(), mac.hostName(), shown ?? ""].filter { !$0.isEmpty })).sorted()
    }

    /// One fact lane per machine a chat is live on: ``lanes`` keeps one lane per id, ``peerCopies`` the other peers that
    /// run the same id, so an id live on two peers reaches the library as two lanes.
    func factLanes() -> [SessionTargetFacts.Lane] {
        lanes.values.flatMap { lane -> [SessionTargetFacts.Lane] in
            let others = (peerCopies[lane.id] ?? []).subtracting([lane.peer].compactMap(\.self)).sorted()
            return [SessionTargetFacts.Lane(lane)] + others.map { peer in
                var copy = SessionTargetFacts.Lane(lane)
                copy.peer = peer
                return copy
            }
        }
    }

    /// The library's answer for `facts`; nil when it does not answer.
    public nonisolated static func sessionTarget(_ facts: SessionTargetFacts) -> SessionTargetReply? {
        WorkspaceCreationFFI.call("session_target", facts, as: SessionTargetReply.self)
    }

    /// The session and host `agent.openSessionTab` binds its tab to: this Mac's chat by acpmux's id
    /// (``localSessionID(_:host:localHost:)``), and a peer's chat as the session this Mac's acpmux
    /// mirrors, with no host (``AgentPeerSession``: the tab binds here, never there). One of this
    /// Mac's own names (`localNames`) is this Mac's host. A Chief home's host (`chief:<home id>`)
    /// and a host that is no peer stay as given; the tab's host check refuses the latter with its own reason.
    func swiftTabSession(_ session: String, host: String?, localHost: String?, localNames: [String] = []) throws(AgentSessionOpenRefusal) -> (session: String, host: String?) {
        let host = host.flatMap { named in
            localNames.contains { $0.caseInsensitiveCompare(named) == .orderedSame } && !named.hasPrefix(ChiefHome.tabHostPrefix) ? localHost : named
        }
        let session = try localSessionID(session, host: host, localHost: localHost)
        guard let peer = host, !peer.hasPrefix(ChiefHome.tabHostPrefix), peer != localHost else { return (session, host) }
        switch lanes.values.peerSession(session, on: peer) {
        case .session(let mirrored): return (mirrored, nil)
        case .unknownSession: throw AgentSessionOpenRefusal.noPeerSession(session, peer)
        case .ambiguous: throw AgentSessionOpenRefusal.ambiguousPeerSession(session, peer)
        case .notAPeer: return (session, host)
        }
    }
}

/// What `session_target` reads (cmux-app-workspace-creation `SessionTargetFacts`, camelCase).
public nonisolated struct SessionTargetFacts: Encodable, Sendable {
    /// One live chat (`TargetLane`).
    public struct Lane: Encodable, Sendable {
        public var id: String
        public var name: String
        public var peer: String?
        public var agentSession: String?
        public var shortName: String?

        public init(id: String, name: String, peer: String?, agentSession: String? = nil, shortName: String? = nil) {
            (self.id, self.name, self.peer, self.agentSession, self.shortName) = (id, name, peer, agentSession, shortName)
        }

        init(_ lane: AgentActivityLane) {
            self.init(id: lane.id, name: lane.name, peer: lane.peer, agentSession: lane.agentSession, shortName: lane.shortName)
        }
    }

    public var session: String
    public var host: String?
    public var localHost: String?
    public var chiefHost: String?
    public var lanesLive: Bool
    public var lanes: [Lane]
    public var peers: [String]
    /// This Mac's own machine names (`local_names`): a host that names one opens here.
    public var localNames: [String]

    public init(session: String, host: String?, localHost: String?, chiefHost: String?, lanesLive: Bool, lanes: [Lane], peers: [String],
                localNames: [String] = []) {
        (self.session, self.host, self.localHost, self.chiefHost) = (session, host, localHost, chiefHost)
        (self.lanesLive, self.lanes, self.peers, self.localNames) = (lanesLive, lanes, peers, localNames)
    }
}

/// `session_target`'s answer (`SessionTarget`, tagged by `kind`): `open` with the session and host to bind, or
/// `refused` with its refusal (`SessionTargetRefusal`, tagged by `kind`).
public nonisolated struct SessionTargetReply: Decodable, Sendable {
    public struct Refusal: Decodable, Sendable {
        public var kind: String
        public var session: String?
        public var peer: String?
        public var host: String?
        public var hosts: [String]?
        public var peers: [String]?
        public var message: String?
    }

    public var kind: String
    public var session: String?
    public var host: String?
    public var refusal: Refusal?
    public var message: String?

    /// The session and host to bind, or the app's localized refusal.
    public func binding() throws(AgentSessionOpenRefusal) -> (session: String, host: String?) {
        if kind == "open", let session { return (session, host) }
        guard let refusal else { throw AgentSessionOpenRefusal(description: message ?? kind) }
        let session = refusal.session ?? ""
        switch refusal.kind {
        case "ambiguousLocal": throw AgentSessionOpenRefusal.ambiguousLocal(session)
        case "noPeerSession": throw AgentSessionOpenRefusal.noPeerSession(session, refusal.peer ?? "")
        case "ambiguousPeerSession": throw AgentSessionOpenRefusal.ambiguousPeerSession(session, refusal.peer ?? "")
        case "ambiguousHosts": throw AgentSessionOpenRefusal.ambiguousHosts(session, refusal.hosts ?? [])
        case "unknownHost": throw AgentSessionOpenRefusal.unknownHost(refusal.host ?? "", refusal.peers ?? [])
        default: throw AgentSessionOpenRefusal(description: message ?? refusal.kind)
        }
    }
}

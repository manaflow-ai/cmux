import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextDaemon
import Foundation

/// Which chat `agent.openSessionTab` and `agent.openSessionWorkspace` (`cmux agent open-tab`, `cmux agent open`) bind,
/// and on which machine, decided by Rust (cmux-app-workspace-creation `session_target`, op
/// `workspace_creation_session_target`) before anything is made, so a refusal makes no workspace.
///
/// Leo, 2026-12-08: "have me be able to see whichever sessions are runnign what, evne if they're remote. our app should
/// bea ble to handle the views". A peer's name in `host` (`--host cmux34`), or a `host/id` id, opens that machine's
/// chat as a remote chat (the session this Mac's acpmux mirrors; RFD 0074, one session, many views); an id live on
/// more than one machine is refused with the machines to choose from; a host that is no peer is refused naming the
/// peers. With no answer from the library, ``AgentLaneStore/tabSession(_:host:localHost:)`` decides as before.
enum AgentSessionTarget {
    /// The session and host an open action's `session` and `host` arguments bind.
    @MainActor static func resolve(_ invocation: ActionInvocation, services: AppServices) throws(AgentSessionOpenRefusal) -> (session: String, host: String?) {
        let session = (invocation["session"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !session.isEmpty else { throw AgentSessionOpenRefusal(description: MiscHandlerStrings.sessionRequired) }
        let host = invocation["host"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        return try resolve(session, host: host, lanes: services.agentLanes, localHost: services.agentTabs.localHost, chiefHost: services.agentTabs.chiefHost)
    }

    /// The session and host `session` on `host` binds, read against `lanes`.
    @MainActor static func resolve(_ session: String, host: String?, lanes: AgentLaneStore, localHost: String?,
                                   chiefHost: String?) throws(AgentSessionOpenRefusal) -> (session: String, host: String?) {
        let facts = WorkspaceCreation.SessionTargetFacts(session: session, host: host, localHost: localHost, chiefHost: chiefHost,
                                                         lanesLive: lanes.live, lanes: lanes.lanes.values.map(\.targetLane), peers: [])
        guard let target = target(facts) else { return try lanes.tabSession(session, host: host, localHost: localHost) }
        return try target.binding()
    }

    /// The library's answer for `facts`; nil when it does not answer.
    static func target(_ facts: WorkspaceCreation.SessionTargetFacts) -> WorkspaceCreation.SessionTarget? {
        WorkspaceCreationFFI.call("session_target", facts, as: WorkspaceCreation.SessionTarget.self)
    }
}

extension AgentActivityLane {
    /// What `session_target` reads of a live chat.
    nonisolated var targetLane: WorkspaceCreation.TargetLane {
        WorkspaceCreation.TargetLane(id: id, name: name, peer: peer, agentSession: agentSession, shortName: shortName)
    }
}

extension WorkspaceCreation.SessionTarget {
    /// The session and host to bind, or the app's localized refusal.
    func binding() throws(AgentSessionOpenRefusal) -> (session: String, host: String?) {
        switch self {
        case let .open(session, host): return (session, host)
        case let .refused(refusal, _): throw refusal.refusal
        }
    }
}

extension WorkspaceCreation.SessionTargetRefusal {
    /// The app's localized refusal.
    var refusal: AgentSessionOpenRefusal {
        switch self {
        case .sessionRequired: AgentSessionOpenRefusal(description: MiscHandlerStrings.sessionRequired)
        case let .ambiguousLocal(session): .ambiguousLocal(session)
        case let .noPeerSession(session, peer): .noPeerSession(session, peer)
        case let .ambiguousPeerSession(session, peer): .ambiguousPeerSession(session, peer)
        case let .ambiguousHosts(session, hosts): .ambiguousHosts(session, hosts)
        case let .unknownHost(host, peers): .unknownHost(host, peers)
        }
    }
}

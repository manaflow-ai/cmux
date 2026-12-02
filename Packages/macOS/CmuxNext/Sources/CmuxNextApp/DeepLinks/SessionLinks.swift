import CmuxNextAgentActivity
import CmuxNextOnboarding
import Foundation

extension SessionLinkGate {
    /// The app's gate: a session is named from its live lane, else from this Mac's engine thread list;
    /// its machine is this Mac's name or the peer's machine name. Any other session is not found. The question shows in the
    /// window the link opens in.
    @MainActor static func app(_ services: AppServices) -> SessionLinkGate {
        SessionLinkGate(lookup: { @MainActor [weak services] id in
            guard let services else { return nil }
            let host = { (peer: String?) in
                peer.map { services.machines.machineName(peer: $0) ?? $0 } ?? services.agentTabs.localHostName ?? SessionLinkSubject.thisMac
            }
            if let lane = AgentLaneStore.shared.lane(id) {
                return SessionLinkSubject(id: id, title: lane.title, harness: lane.harness, host: host(lane.peer))
            }
            // A chat of this Mac's engine, open in no tab (closed, or started on the iPhone): its new tab's
            // page opens it (``AgentPaneEngineLink``).
            _ = services.agentTabs
            guard let row = EngineChats.shared?.row(id), !row.isChief else { return nil }
            return SessionLinkSubject(id: id, title: row.title, harness: nil, host: host(nil))
        }, askOpen: { @MainActor subject, window in
            await SessionLinkGate.ask(subject, in: window)
        })
    }
}

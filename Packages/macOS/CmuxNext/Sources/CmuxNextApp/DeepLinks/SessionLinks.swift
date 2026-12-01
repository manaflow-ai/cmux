import CmuxNextAgentActivity
import CmuxNextOnboarding
import Foundation

extension SessionLinkGate {
    /// The app's gate: a session is named from its live lane; its machine is this Mac's name or
    /// the peer's machine name. A session with no lane is not found. The question shows in the
    /// window the link opens in.
    @MainActor static func app(_ services: AppServices) -> SessionLinkGate {
        SessionLinkGate(lookup: { @MainActor [weak services] id in
            guard let services else { return nil }
            let host = { (peer: String?) in
                peer.map { services.machines.machineName(peer: $0) ?? $0 } ?? services.agentTabs.localHostName ?? SessionLinkSubject.thisMac
            }
            guard let lane = AgentLaneStore.shared.lane(id) else { return nil }
            return SessionLinkSubject(id: id, title: lane.title, harness: lane.harness, host: host(lane.peer))
        }, askOpen: { @MainActor subject, window in
            await SessionLinkGate.ask(subject, in: window)
        })
    }
}

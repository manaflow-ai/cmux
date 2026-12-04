public import CmuxNextDaemon

extension DaemonService {
    /// Tab `surface` is `agent`'s own browser tab, used now (`frontend-browser-tab-agent-v1`): the
    /// daemon names the agent in `browser list` (`extra.agent`) and closes the tab after 30 minutes
    /// unused. For the tab `cmux browser right --agent NAME` opened in the agent profile, never the
    /// person's. An older daemon keeps no agent tabs: nothing is sent and the tab stays as it was.
    @MainActor public func claimAgentBrowserTab(_ surface: SurfaceID, agent: String) {
        guard supports(DaemonCapability.frontendBrowserTabAgent.rawValue) else { return }
        send("claim-agent-browser-tab") { try await $0.request(ClaimAgentBrowserTabRequest(surface: surface, agent: agent)) }
    }
}

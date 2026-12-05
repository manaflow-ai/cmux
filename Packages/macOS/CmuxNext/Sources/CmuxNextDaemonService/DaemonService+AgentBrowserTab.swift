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

    /// The person used browser tab `surface` (chose focus in it, clicked or typed in it): it becomes
    /// theirs, never an agent's again (`frontend-browser-tab-person-v1`).
    @MainActor public func giveBrowserTabToPerson(_ surface: SurfaceID) {
        guard supports(DaemonCapability.frontendBrowserTabPerson.rawValue) else { return }
        send("person-browser-tab") { _ = try await $0.request(PersonBrowserTabRequest(surface: surface, person: true)) }
    }

    /// The app shows browser tab `surface` now, or stopped: a shown agent tab is never closed.
    @MainActor public func setBrowserTabInView(_ surface: SurfaceID, _ shown: Bool) {
        guard supports(DaemonCapability.frontendBrowserTabPerson.rawValue) else { return }
        send("browser-tab-in-view") { _ = try await $0.request(PersonBrowserTabRequest(surface: surface, inView: shown)) }
    }

    /// The person used `tab` (selected, focused, clicked or typed in it): a browser tab is theirs.
    @MainActor public func personUsed(_ tab: TabModel?) {
        guard let tab, tab.kind == .browser else { return }
        giveBrowserTabToPerson(tab.surface)
    }

    /// A pane shows `new` in place of `old`: a browser tab on screen is never closed by the agent
    /// tab reaper, and one that leaves the screen starts its idle period again.
    @MainActor public func reportShownBrowserTab(from old: TabModel?, to new: TabModel?) {
        guard old?.surface != new?.surface else { return }
        if let old, old.kind == .browser { setBrowserTabInView(old.surface, false) }
        if let new, new.kind == .browser { setBrowserTabInView(new.surface, true) }
    }
}

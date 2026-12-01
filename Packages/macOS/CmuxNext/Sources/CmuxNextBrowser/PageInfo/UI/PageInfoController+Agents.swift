import Foundation

extension PageInfoController {
    /// Reads "Agents on this site" for the opened site (RFD 0125 D9); the main page redraws when the rows arrive.
    func loadAgents() {
        agentTask?.cancel()
        model.agents = nil
        guard let source = agentSource(), let host = model.site.host else { return }
        agentTask = Task { [weak self] in
            let agents = await source.agents(onSite: host)
            guard !Task.isCancelled, let self else { return }
            self.model.agents = agents
            if self.isShown, self.model.page == .main { self.render() }
        }
    }

    /// The row's Revoke: the row goes at once, then the daemon's answer reads the table again.
    func revokeGrant(_ id: String) {
        guard let source = agentSource() else { return }
        model.agents = model.agents?.revoking(id)
        if isShown, model.page == .main { render() }
        Task { [weak self] in
            _ = await source.revokeGrant(id)
            self?.loadAgents()
        }
    }
}

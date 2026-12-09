import CmuxNextHibernation
import CmuxNextSettings

extension BrowserHibernation {
    /// `browser.hibernation` (every build, read-only): the setting, and per browser tab its lifecycle phase, whether
    /// an agent or a script opened it (`TabAgentMarks.opened`, `HibernationPlanner.agentPageMinutes`), why it is kept,
    /// how long it has been hidden and when its timeout makes it due. A NIGHTLY read-back of cmux#76601's discards.
    func report() -> CmuxNextSettings.JSONValue {
        guard let cache else { return .null }
        let now = self.now()
        let number = { (value: Double) in CmuxNextSettings.JSONValue.number((value * 10).rounded() / 10) }
        let keys = Set(cache.browsers.keys).union(history.hiddenAt.keys).union(exemptions.keys).sorted()
        let tabs: [CmuxNextSettings.JSONValue] = keys.map { key in
            let opened = cache.agentMarks.opened.contains(key)
            let hidden = history.hiddenAt[key].map { (now - $0).seconds }
            let discards = setting.isEnabled && HibernationPlanner.discardsOnItsOwn(setting, agentOpened: opened)
            let planned = opened && !setting.discardsAutomatically ? HibernationPlanner.agentPageSetting(setting) : setting
            let threshold = discards ? HibernationPlanner.threshold(planned, pressure: pressure) : nil
            var fields: [String: CmuxNextSettings.JSONValue] = [
                "key": .string(key),
                "phase": .string(String(describing: cache.lifecycle.phase(key))),
                "page": .bool(cache.browsers[key] != nil),
                "agent_opened": .bool(opened),
                "agent_driven": .bool(cache.agentMarks.tabs.contains(key)),
                "exemption": exemptions[key].map { .string($0.rawValue) } ?? .null,
                "hidden_s": hidden.map(number) ?? .null,
                "threshold_s": threshold.map(number) ?? .null,
                "due_in_s": threshold.flatMap { limit in hidden.map { number(limit - $0) } } ?? .null,
                "frozen": .bool(frozen.contains(key)),
                "neighbor": .bool(awakeNeighbors.contains(key)),
                "leased": .bool(leased.contains(key)),
                "focus_count": .number(Double(recentFocusCount(key, now: now))),
            ]
            if let used = history.agentUsedAt[key] { fields["agent_used_ago_s"] = number((now - used).seconds) }
            return .object(fields)
        }
        return .object([
            "enabled": .bool(setting.isEnabled),
            "discards_automatically": .bool(setting.discardsAutomatically),
            "neighbor_radius": .number(Double(neighborRadius)),
            "pressure": .string(pressure.rawValue),
            "agent_page_minutes": .number(HibernationPlanner.agentPageMinutes),
            "pending_agent_surfaces": .number(Double(cache.agentMarks.surfaces.count)),
            "hibernated_count": .number(Double(hibernatedCount)),
            "tabs": .array(tabs),
        ])
    }
}

nonisolated extension AgentChatDetail {
    /// A summary's `recentSubagents`: each entry with an id and a state; others are skipped.
    static func subagents(_ value: Any?) -> [Subagent] {
        (value as? [Any] ?? []).compactMap { item in
            guard let item = item as? [String: Any], let id = item["id"] as? String, !id.isEmpty,
                  let state = item["state"] as? String, !state.isEmpty else { return nil }
            let text = { (key: String) in (item[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            return Subagent(id: id, parent: text("parent"), title: text("title"), state: state)
        }
    }
}

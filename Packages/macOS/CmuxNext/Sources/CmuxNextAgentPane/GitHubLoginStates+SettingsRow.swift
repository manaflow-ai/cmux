public import CmuxNextCloud
public import CmuxNextSettings

extension GitHubLoginStates {
    /// The machine row with its `github_login` member (`state`, `label`, `next_step`: the Rust reconciler's last
    /// `sync-github-login` answer, RFD 0241), which Settings > Cloud > Use my GitHub login lists; a machine with no
    /// answer yet keeps its row as is. Here, not in CmuxNextCloud, because the row is Settings' JSONValue.
    public func row(_ row: CmuxNextSettings.JSONValue, id: String) -> CmuxNextSettings.JSONValue {
        guard let entry = byMachine[id], case .object(var members) = row else { return row }
        members["github_login"] = .object(["state": .string(entry.state), "label": .string(entry.label),
                                           "next_step": entry.nextStep.map(CmuxNextSettings.JSONValue.string) ?? .null])
        return .object(members)
    }
}

public import CmuxNextDaemon
public import Foundation
public import Observation

/// Each machine's GitHub login state as the last `sync-github-login` answered (RFD 0241, Settings states):
/// the bundled cmux's reconciler decides `state`, `label` and `next_step` (cmux-tui
/// `carrier/github_login_sync.rs`); this only keeps the latest answer for Settings > Cloud >
/// Use my GitHub login. Only the flagged op (`CMUX_GITHUB_LOGIN_SYNC=1`) answers with a state,
/// so without the flag nothing is recorded and Settings shows nothing new.
@MainActor @Observable
public final class GitHubLoginStates {
    public struct Entry: Equatable, Sendable {
        /// The reconciler's state (`synced`, `shared_machine`, ...).
        public let state: String
        /// The state as Settings shows it.
        public let label: String
        /// The one next step, when there is one.
        public let nextStep: String?

        public init(state: String, label: String, nextStep: String?) {
            self.state = state
            self.label = label
            self.nextStep = nextStep
        }

        /// The entry a `sync-github-login` answer line carries, or nil (an older cmux, or the unflagged op).
        public init?(answer: [String: Any]) {
            guard let state = answer["state"] as? String, !state.isEmpty else { return nil }
            self.init(state: state, label: answer["label"] as? String ?? state,
                      nextStep: (answer["next_step"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    public private(set) var byMachine: [String: Entry] = [:]

    /// Nonisolated so a ``CloudDaemon`` (each copy shares it) makes one wherever it is built.
    public nonisolated init() {}

    public func record(_ id: String, _ entry: Entry) {
        if byMachine[id] != entry { byMachine[id] = entry }
    }

    /// The machine row with its `github_login` member (`state`, `label`, `next_step`), which Settings > Cloud >
    /// Use my GitHub login lists; a machine with no answer yet keeps its row as is.
    public func row(_ row: JSONValue, id: String) -> JSONValue {
        guard let entry = byMachine[id], case .object(var members) = row else { return row }
        members["github_login"] = .object(["state": .string(entry.state), "label": .string(entry.label),
                                           "next_step": entry.nextStep.map(JSONValue.string) ?? .null])
        return .object(members)
    }
}

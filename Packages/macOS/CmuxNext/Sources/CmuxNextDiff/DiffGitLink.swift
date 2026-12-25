public import CmuxNextAgentPane
public import Foundation

/// Git link seam (`AgentPaneGitLink` in `CmuxNextDaemonService`) so `CmuxNextDiff` does not depend on `CmuxNextDaemonService`.
@MainActor
public protocol DiffGitLink: AnyObject {
    var isLocal: Bool { get }
    var sendsDiffComments: Bool { get }
    func read(_ request: AgentPaneGitRequest) async throws(AgentPaneGitFailure) -> Data
    func readFingerprint(path: String, scope: String) async throws(AgentPaneGitFailure) -> Data
    func write(_ request: AgentPaneGitWrite, in repository: String) async throws(AgentPaneGitFailure) -> Data
}

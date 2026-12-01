import Foundation

/// The page's git reads (`git.*` on the session host, the folder's GitHub repository), and the Changes
/// view's Stage and Create PR.
@MainActor
enum AgentPaneTransportReply {
    static func reply(to request: AgentPaneRequest, in model: AgentPaneModel) async -> [String: Any] {
        switch request {
        case .git(let git):
            guard let onGit = model.onGit else { return AgentPaneModel.gitFailure(.notConnected) }
            do {
                let data = try await onGit(git)
                // A git.diff with patches can be many megabytes: parse it off the main actor (cx-9c8m).
                guard let value = await AgentPaneModel.parseGitReply(data)?.value else {
                    return AgentPaneModel.gitFailure(.failed)
                }
                return AgentPaneReply.success(value)
            } catch {
                return AgentPaneModel.gitFailure(error as? AgentPaneGitFailure ?? .failed)
            }
        case .invalidGit(let method):
            let message = AgentPaneGitWrite.methods.contains(method) ? AgentPaneModel.gitWriteFailedMessage : AgentPaneModel.gitFailedMessage
            return AgentPaneModel.gitFailure(.invalidRequest, message: message)
        case .gitStage(let stage): return await AgentPaneGitStage.reply(to: stage, in: model)
        case .gitPullRequest(let pullRequest): return await AgentPaneGitPullRequest.reply(to: pullRequest, in: model)
        case .githubRepository(let cwd): return AgentPaneReply.success(["repository": (await AgentPaneGitHubRepository.read(at: cwd)).map { $0 as Any } ?? NSNull()])
        default: return AgentPaneModel.unsupported(String(describing: request))
        }
    }
}

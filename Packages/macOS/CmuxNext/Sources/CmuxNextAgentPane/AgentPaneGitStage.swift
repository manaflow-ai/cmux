public import CmuxNextAgentGit
import Foundation

nonisolated extension AgentPaneGitStage {
    /// How long git may take before the request fails.
    static let timeout: Duration = .seconds(20)

    /// Runs the request where ``AgentPaneGitProcess/place(_:roots:home:)`` allows (`home` defaults
    /// to the user's). Nil on success, else git's message or why it did not run.
    @concurrent public static func run(_ request: AgentPaneGitStage, roots: [String], home: String? = nil) async -> String? {
        switch await AgentPaneGitProcess.place(request.cwd, roots: roots, home: home ?? NSHomeDirectory()) {
        case .refused(let message): return message
        case .folder(let folder):
            guard let hunk = request.hunk else { return await AgentPaneGitProcess.run(request.arguments(in: folder), timeout: timeout) }
            return await runHunk(hunk, of: request.paths, unstage: request.action == .unstage, in: folder)
        }
    }

    /// Reads the file's diff as `git.diff` does (the index against the worktree to stage, HEAD
    /// against the index to unstage), and applies its hunk whose lines are `hunk` to the index. A
    /// rename reads both of its paths, so its hunks pair as the view's do. Blank context lines read
    /// as " " whatever the user's `diff.suppressBlankEmpty`, as the view shows them.
    private static func runHunk(_ hunk: [String], of paths: [String], unstage: Bool, in folder: String) async -> String? {
        let read = ["-C", folder, "-c", "diff.suppressBlankEmpty=false", "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-relative",
                    "--ignore-submodules=dirty", "-M", "--src-prefix=a/", "--dst-prefix=b/"]
            + (unstage ? ["--cached"] : []) + ["--"] + paths.map { ":(top,literal)" + $0 }
        let diff = await AgentPaneGitProcess.output(read, timeout: timeout)
        guard diff.status == 0 else { return diff.message }
        guard let patch = AgentPaneGitHunk.patch(of: hunk, in: diff.text) else { return hunkMovedMessage }
        let apply = ["-C", folder, "apply", "--cached", "--whitespace=nowarn"] + (unstage ? ["--reverse"] : []) + ["-"]
        return await AgentPaneGitProcess.run(apply, input: Data(patch.utf8), timeout: timeout)
    }
}

nonisolated extension AgentPaneGitStage {
    /// `git.stage` or `git.unstage` arrived without a real click or key press in the pane.
    public static var needsGestureMessage: String {
        String(localized: "agentPane.error.gitStageGesture", defaultValue: "Staging needs a click or key press in the pane.",
               bundle: .localizedModule)
    }

    /// `git.stage` or `git.unstage` whose params break its contract.
    public static var invalidMessage: String {
        String(localized: "agentPane.error.gitStageInvalid", defaultValue: "The app refused the staging request.", bundle: .localizedModule)
    }

    /// The hunk is not in the file's diff any more (the file changed since the view read it).
    static var hunkMovedMessage: String {
        // retry-prompt-ok: staging a hunk changes the index (a side effect); the diff view refreshing itself on file change is the root fix, in webviews
        String(localized: "agentPane.error.gitHunkMoved", defaultValue: "That change is no longer in the file. Refresh and try again.",
               bundle: .localizedModule)
    }

    /// The repository is outside the pane's folders.
    static var outsideMessage: String {
        String(localized: "agentPane.error.gitStageOutside", defaultValue: "That folder is outside this chat's folders.",
               bundle: .localizedModule)
    }

    /// `git.stage` / `git.unstage` (nil: params that break the contract): spends `model`'s GRANT
    /// credit, then runs git in the chat's folder, for a chat on this Mac only.
    @MainActor static func reply(to request: AgentPaneGitStage?, in model: AgentPaneModel) async -> [String: Any] {
        guard let request else { return AgentPaneReply.failure(code: "native.invalid_request", message: invalidMessage) }
        guard model.gitWritesHere?() == true else {
            return AgentPaneReply.failure(code: "git.remote", message: AgentPaneGitProcess.remoteMessage)
        }
        guard model.transport.gestures.consume() else {
            return AgentPaneReply.failure(code: AgentPaneTransportError.gestureRequired.rawValue,
                                          message: needsGestureMessage, details: nil, retryable: nil, origin: "native")
        }
        if let message = await run(request, roots: model.fileOpenRoots()) {
            return AgentPaneReply.failure(code: "git.failed", message: message)
        }
        return AgentPaneReply.success()
    }
}

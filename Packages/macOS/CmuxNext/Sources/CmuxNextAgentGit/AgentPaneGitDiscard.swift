import Foundation

/// The diff tab's Revert (D3, the Codex Review pane's): it throws away changes git keeps nowhere,
/// so the diff tab asks first for files (DiffPageProvider+Revert.swift) and offers Undo for a hunk.
/// `git.discard {cwd, paths, scope}` reverts whole files; `git.discardHunk {cwd, paths, scope, hunk}`
/// one hunk of one file (its lines as the diff showed them, as for Stage hunk). `scope` is what the
/// page shows, and so what the person sees go:
/// - `unstaged`: the work tree goes back to the index. Staged changes stay.
/// - `uncommitted`: the index and the work tree go back to HEAD. Staged changes go too.
/// A file git does not track (new in the work tree, intent-to-add, or new in the index for
/// `uncommitted`) goes to the Trash with its content, never `rm`, so the person can still take it
/// back. Only a file git itself lists as untracked or new moves, and only when its folder resolves
/// inside the repository. A submodule is refused: its checkout is never reset.
/// A hunk is reverse-applied to the work tree only, from the App's own read of the file's diff; a
/// hunk that is not in that read, one that creates or deletes the file (a whole-file revert, which
/// asks first), or (for `uncommitted`) a file with staged changes, reverts nothing.
/// Every git run turns off submodule recursion and the fsmonitor hook (``git(_:)``).
public nonisolated struct AgentPaneGitDiscard: Equatable, Sendable {
    /// The folder the request runs in, absolute.
    public let cwd: String
    /// Files relative to the top of `cwd`'s repository, as the diff names them.
    public let paths: [String]
    /// `unstaged` or `uncommitted`.
    public let scope: AgentPaneGitScope
    /// One hunk of `paths[0]` (whose rename source is `paths[1]`); nil for whole files.
    public let hunk: [String]?

    /// What a revert did.
    public enum Outcome: Equatable, Sendable {
        /// Done. `undo` puts a reverted hunk back; nil for files.
        case reverted(undo: Undo?)
        /// Nothing or not all of it reverted: git's message, or why it did not run.
        case failed(String)
    }

    /// A reverted hunk's way back: its patch, which `git apply` applies again, while the file's
    /// content is still what the revert left (`hash`, git's blob id of the work-tree file).
    public struct Undo: Equatable, Sendable {
        public let patch: String
        /// The file, relative to the repository's top.
        public let path: String
        public let hash: String

        public init(patch: String, path: String, hash: String) {
            self.patch = patch
            self.path = path
            self.hash = hash
        }
    }

    /// Nil unless `method` is `git.discard` or `git.discardHunk`, `scope` is `unstaged` or
    /// `uncommitted`, `cwd` is absolute, and `paths` holds 1 to ``AgentPaneGitStage/maximumPaths``
    /// distinct relative paths that stay inside the repository; a hunk request names one path (two
    /// for a rename) and a hunk with at least one change.
    public init?(method: String, params: [String: Any]?) {
        let hunk: [String]?
        switch method {
        case "git.discard": hunk = nil
        case "git.discardHunk":
            guard let lines = params?["hunk"] as? [String], AgentPaneGitStage.isHunk(lines) else { return nil }
            hunk = lines
        default: return nil
        }
        guard let raw = params?["scope"] as? String, let scope = AgentPaneGitScope(rawValue: raw),
              scope == .unstaged || scope == .uncommitted,
              let cwd = params?["cwd"] as? String, cwd.hasPrefix("/"), !cwd.contains("\0"),
              let paths = params?["paths"] as? [String], (1...AgentPaneGitStage.maximumPaths).contains(paths.count),
              Set(paths).count == paths.count, hunk == nil || paths.count <= 2,
              paths.allSatisfy(AgentPaneGitStage.isInside) else { return nil }
        self.cwd = cwd
        self.paths = paths
        self.scope = scope
        self.hunk = hunk
    }
}

import Foundation

/// The Changes view's Stage and Unstage (cx-tcwj, Codex desktop's staging): `git.stage` and
/// `git.unstage` with `{cwd, paths}`. The App runs `git add` or `git restore --staged` in `cwd` on
/// those files, as the user's own git does. Stage hunk and Unstage hunk (cx-ncc.74) are
/// `git.stageHunk` and `git.unstageHunk` with `{cwd, paths: [path, previous path of a rename], hunk}`: `hunk` is one hunk's
/// lines as `git.diff` showed them; the App finds that hunk in its own read of the file's diff and
/// applies only it to the index, so the page never writes content into it. Each needs a real click
/// or key in the pane, `cwd` inside the pane's folders, and paths that never leave the repository.
public nonisolated struct AgentPaneGitStage: Equatable, Sendable {
    public enum Action: String, Sendable {
        case stage, unstage
    }

    public let action: Action
    /// The chat's folder, absolute.
    public let cwd: String
    /// Files relative to the top of `cwd`'s repository, as `git.diff` names them.
    public let paths: [String]
    /// One hunk of `paths[0]` (whose rename source is `paths[1]`): its lines, each ` `, `-` or `+`
    /// then the text; nil for whole files.
    public let hunk: [String]?

    /// The most files one request names.
    public static let maximumPaths = 1000
    /// The longest hunk one request names, in UTF-8 bytes.
    public static let maximumHunkBytes = 1 << 20
    /// How long git may take before the request fails.

    /// Nil unless `method` is `git.stage`, `git.unstage`, `git.stageHunk` or `git.unstageHunk`, `cwd`
    /// is absolute, and `paths` holds 1 to ``maximumPaths`` relative paths without NUL or `.`, `..`
    /// or empty segments; a hunk request names one path (two for a rename) and a ``isHunk(_:)`` hunk.
    public init?(method: String, params: [String: Any]?) {
        let action: Action
        let hunk: [String]?
        switch method {
        case "git.stage": (action, hunk) = (.stage, nil)
        case "git.unstage": (action, hunk) = (.unstage, nil)
        case "git.stageHunk", "git.unstageHunk":
            guard let lines = params?["hunk"] as? [String], Self.isHunk(lines) else { return nil }
            (action, hunk) = (method == "git.stageHunk" ? .stage : .unstage, lines)
        default: return nil
        }
        guard let cwd = params?["cwd"] as? String, cwd.hasPrefix("/"), !cwd.contains("\0"),
              let paths = params?["paths"] as? [String], (1...Self.maximumPaths).contains(paths.count),
              hunk == nil || paths.count <= 2, paths.allSatisfy(Self.isInside) else { return nil }
        self.action = action
        self.cwd = cwd
        self.paths = paths
        self.hunk = hunk
    }

    /// Hunk lines: each ` `, `-` or `+` then text without a line break or NUL, at least one of them
    /// a change, at most ``maximumHunkBytes`` in all.
    package static func isHunk(_ lines: [String]) -> Bool {
        lines.contains { $0.utf8.first == UInt8(ascii: "-") || $0.utf8.first == UInt8(ascii: "+") }
            && lines.reduce(0) { $0 + $1.utf8.count + 1 } <= maximumHunkBytes
            && lines.allSatisfy { line in
                AgentPaneGitHunk.isHunkRow(line) && !line.utf8.contains { $0 == 0x0A || $0 == 0x0D || $0 == 0 }
            }
    }

    /// A path that names something under the repository's top and never the top itself: relative,
    /// no NUL, no `.`, `..` or empty segment (so not `.`, `a/.` or `a//b`).
    package static func isInside(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.contains("\0")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
    }

    /// git's arguments in `folder`, the chat's folder resolved. Literal pathspecs from the
    /// repository's top after `--`: a file named like an option or a glob is that file, and a chat
    /// in a subfolder names files as `git.diff` does.
    package func arguments(in folder: String) -> [String] {
        let pathspecs = paths.map { ":(top,literal)" + $0 }
        switch action {
        case .stage: return ["-C", folder, "add", "--"] + pathspecs
        case .unstage: return ["-C", folder, "restore", "--staged", "--"] + pathspecs
        }
    }
}

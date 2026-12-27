import CmuxNextPageContract
import Foundation

/// A chat turn's changes as one unified patch the diff page reads (D2, Last turn): the session
/// host's `git.checkpoint.diff` reply (`git.diff`'s shape: `files` with `path`, `previous_path`,
/// `status`, `binary`, and each file's `patch` from its first `@@` line) with the git headers put
/// back, so the page opens it as the sidecar's `patch` source.
///
/// A cmux checkpoint is not a plain commit (its tree holds the worktree, index and untracked
/// trees), so neither the sidecar nor the page can diff a pair with git: the session host must.
/// Follow-up (diff-host.md, logic in Rust): a raw patch option on `git.checkpoint.diff`, then this
/// type only relays it.
nonisolated enum DiffTurnPatch {
    /// The request path of the tab's turn patch in its grant's manifest.
    static let requestPath = "/turn.patch"
    /// The page's `DiffSource` for the turn: the page names a patch source Last turn.
    static let pageSource: JSONValue = ["kind": "patch", "path": .string(requestPath)]

    /// Whether the page's `sessionOpen` params open the turn patch.
    static func opens(_ params: [String: JSONValue]) -> Bool {
        params["source"]?["kind"]?.stringValue == "patch" && params["source"]?["path"]?.stringValue == requestPath
    }

    /// The patch of every file in `diff`, in its order. A file the session host cut short ends
    /// with the part of its last hunk that came, its counts fixed; a file with no patch (binary,
    /// too large) keeps its header.
    static func make(_ diff: JSONValue) -> String {
        DiffUnifiedPatchEngine().makeTurnPatch(diff)
    }

    /// `patch` cut short at a line end: its last hunk's header counts the lines that came, so
    /// the page reads the hunks it has.
    static func cutHunks(_ patch: String) -> String {
        DiffUnifiedPatchEngine().cutHunks(patch)
    }

    /// `path` in git's C-style quotes when it holds a quote, a backslash or a control character.
    static func quoted(_ path: String) -> String {
        DiffUnifiedPatchEngine().quoted(path)
    }
}

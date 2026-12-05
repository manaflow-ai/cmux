//! What a harness reads as it starts in a checkout that fills head first: the root's own
//! files, the harness folders ([`HEAD_DIRS`]) and, for a chat opened below the root, each
//! folder on its path with its own files. Shared by the repo pick's `cmux repo hold`
//! (cmux-tui) and the Mac folder seed (cmux-tui-core `git_seed`), the two producers that
//! mark [`crate::sync_barrier::Sync::head_ready`] (cmuxterm-hq goals/cloud-no-network-wait.md).

use std::path::Path;

/// The folders a harness reads at start, beside a folder's own files (the repo pick's
/// `head_dirs` in cmux-cloud-start-core `machine_repo/step.sh`). `.agents`: Codex reads the
/// project's `.agents/skills` as it starts.
pub const HEAD_DIRS: &[&str] =
    &[".agents", ".claude", ".codex", ".cursor", ".gemini", ".github", ".vscode", ".devcontainer"];

/// The files an agent reads first in a folder below the head, by name (RFD 0206, "agent habits"):
/// its instructions, its package manifest and its lockfile. The root's and the subpath folders'
/// own are in the head already; a monorepo's nested ones (`crates/x/Cargo.toml`,
/// `packages/web/package.json`, `app/CLAUDE.md`) are not, so a seed checks these out first,
/// before the files history says are hot. Small files: their whole cost is the fetch.
pub const HABIT_FILES: &[&str] = &[
    "AGENTS.md",
    "CLAUDE.md",
    "CLAUDE.local.md",
    "GEMINI.md",
    "Cargo.toml",
    "Cargo.lock",
    "package.json",
    "package-lock.json",
    "pnpm-lock.yaml",
    "pnpm-workspace.yaml",
    "yarn.lock",
    "bun.lock",
    "tsconfig.json",
    "go.mod",
    "go.sum",
    "pyproject.toml",
    "uv.lock",
    "poetry.lock",
    "requirements.txt",
    "Gemfile",
    "Gemfile.lock",
    "Package.swift",
    "Package.resolved",
    "build.gradle",
    "build.gradle.kts",
    "pom.xml",
    "Makefile",
    "justfile",
];

/// Whether the file at `relative` (`/`-separated) is one an agent reads first by habit
/// ([`HABIT_FILES`]), wherever it is. Never a file inside `.git`.
pub fn habit_file(relative: &str) -> bool {
    let name = relative.rsplit('/').next().unwrap_or(relative);
    HABIT_FILES.contains(&name) && !relative.split('/').any(|part| part == ".git")
}

/// The head's harness settings that run a command when the harness starts (hooks): a start at
/// the head would run them on a partial checkout, so such a head is never marked.
///
/// Codex's project `.codex/config.toml` and `.codex/hooks.json` are: their hooks and MCP servers
/// run outside the PreToolUse gate acpmux gives a Codex start at the head
/// (acpmux `codex_repo_gate.rs`).
///
/// A project `.mcp.json` is not one of them. Its stdio servers start outside the tool gate too,
/// but acpmux's Claude Code replaces each one Claude would run with the same server under
/// `cmux repo mcp-lazy`, which starts it once the whole checkout is in (acpmux
/// `agent_tools::project_mcp`), and Codex does not read it.
pub const START_SETTINGS: &[&str] = &[
    ".claude/settings.json",
    ".claude/settings.local.json",
    ".codex/config.toml",
    ".codex/hooks.json",
];

/// Whether the head of `root` may be marked ready. `folders`: the folders below `root`,
/// relative, whose own files and harness folders the head holds too (a chat's subpath and
/// its parents). In none of them is one of [`START_SETTINGS`], and no symlink there or in
/// their [`HEAD_DIRS`] points at what the head left out (a `CLAUDE.md` linked into
/// `docs/`): a start would read no instructions where the whole checkout has them. Nor
/// does any of them link to a folder: a `.claude -> .` resolves, but the head holds only
/// its target's own files, not the `skills/` below it a start would read.
pub fn head_allowed(root: &Path, folders: &[&Path]) -> bool {
    std::iter::once(root.to_path_buf()).chain(folders.iter().map(|folder| root.join(folder))).all(
        |dir| {
            START_SETTINGS
                .iter()
                .all(|settings| std::fs::symlink_metadata(dir.join(settings)).is_err())
                && !links_out_of_the_head(&dir, 0)
        },
    )
}

/// Whether the file at `relative` (to the root, `/`-separated) is in the head of a chat opened
/// at `subpath` (`a/b`, empty for the root): a file of the root or of a folder on the subpath,
/// or one anywhere in their [`HEAD_DIRS`]. The Mac's held copy (cmux-tui `link::seed_cli`)
/// sends these first, for the machine to mark with [`head_allowed`].
pub fn in_head(relative: &str, subpath: &str) -> bool {
    let subpath = subpath.trim_matches('/');
    let mut folders = vec![""];
    if !subpath.is_empty() {
        folders.extend(subpath.match_indices('/').filter_map(|(at, _)| subpath.get(..at)));
        folders.push(subpath);
    }
    folders.iter().any(|folder| {
        let rest = if folder.is_empty() {
            Some(relative)
        } else {
            relative.strip_prefix(*folder).and_then(|rest| rest.strip_prefix('/'))
        };
        rest.is_some_and(|rest| match rest.split_once('/') {
            None => true,
            Some((first, _)) => HEAD_DIRS.contains(&first),
        })
    })
}

/// A symlink in `dir` (and, from a head folder, in [`HEAD_DIRS`]) whose target is not there
/// or is a folder.
fn links_out_of_the_head(dir: &Path, depth: usize) -> bool {
    let Ok(entries) = std::fs::read_dir(dir) else { return false };
    entries.flatten().any(|entry| {
        let path = entry.path();
        let Ok(kind) = entry.file_type() else { return true };
        if kind.is_symlink() {
            return std::fs::metadata(&path).ok().is_none_or(|target| target.is_dir());
        }
        let harness = depth == 0 && HEAD_DIRS.iter().any(|d| entry.file_name() == *d);
        kind.is_dir()
            && (harness || depth > 0)
            && depth < 8
            && links_out_of_the_head(&path, depth + 1)
    })
}

#[cfg(test)]
#[path = "harness_head_tests.rs"]
mod tests;

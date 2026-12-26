//! Chats are linked by path, never copied. Conductor ran Claude Code in each
//! workspace's folder, so its transcripts sit in Claude Code's own store
//! (`~/.claude/projects/<slug>/*.jsonl`), where cmux's project scan and
//! `claude --resume` already find them. Codex keeps its sessions by `cwd`
//! under `~/.codex/sessions`, which the same scan reads.

use std::collections::HashSet;
use std::ffi::OsString;
use std::path::{Path, PathBuf};

use serde::Serialize;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ChatLink {
    /// The Claude Code project folder for the workspace's path.
    pub claude_folder: PathBuf,
    /// Transcripts in it.
    pub transcripts: usize,
}

/// Claude Code's folder name for `path`: every character that is not an
/// ASCII letter or digit becomes `-`.
pub fn claude_slug(path: &Path) -> String {
    let text = path.to_string_lossy();
    let mut out = String::with_capacity(text.len());
    if text.is_ascii() {
        for &b in text.as_bytes() {
            out.push(if b.is_ascii_alphanumeric() { char::from(b) } else { '-' });
        }
    } else {
        for c in text.chars() {
            out.push(if c.is_ascii_alphanumeric() { c } else { '-' });
        }
    }
    out
}

/// The workspace's Claude Code transcripts, if any.
pub fn claude_chats(home: &Path, workspace: &Path) -> Option<ChatLink> {
    let projects_dir = home.join(".claude").join("projects");
    claude_chats_in(&projects_dir, None, workspace)
}

/// Lists all project directory names under `<home>/.claude/projects`, or `None` if absent.
pub(crate) fn claude_project_dirs(projects_dir: &Path) -> Option<HashSet<OsString>> {
    let entries = std::fs::read_dir(projects_dir).ok()?;
    let mut out = HashSet::new();
    for entry in entries.flatten() {
        out.insert(entry.file_name());
    }
    Some(out)
}

pub(crate) fn claude_chats_in(
    projects_dir: &Path,
    known_dirs: Option<&HashSet<OsString>>,
    workspace: &Path,
) -> Option<ChatLink> {
    let slug = claude_slug(workspace);
    if let Some(known) = known_dirs
        && !known.contains(std::ffi::OsStr::new(&slug))
    {
        return None;
    }
    let folder = projects_dir.join(&slug);
    let transcripts = std::fs::read_dir(&folder)
        .ok()?
        .filter_map(Result::ok)
        .filter(|entry| {
            let name = entry.file_name();
            Path::new(&name).extension().is_some_and(|ext| ext == "jsonl")
        })
        .count();
    (transcripts > 0).then_some(ChatLink { claude_folder: folder, transcripts })
}

#[cfg(test)]
#[path = "chats_tests.rs"]
mod tests;

//! One module per built-in store format. File-per-chat stores implement
//! `list` + `read`; database stores implement `read_store`.

mod amp;
mod antigravity;
mod auggie;
mod claude;
mod claude_desktop;
mod codex;
mod continue_dev;
mod copilot;
mod crush;
mod cursor;
mod droid;
mod gemini;
mod goose;
mod grok;
mod grok_cli;
mod kimi;
mod muse;
mod opencode;
pub use codex::forget as forget_codex_reads;
pub use codex::{CodexThreadRow, thread_rows as codex_thread_rows};
pub use opencode::find_session as find_opencode_session;
mod openhands;
mod pi;
mod qwen;
mod vscode_tasks;

use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use crate::entry::{AdapterKind, ChatEntry};
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState, KeptRead};

/// Crush project data dirs listed in a global `projects.json`.
pub(crate) fn crush_project_dirs(index: &Path) -> Vec<PathBuf> {
    crush::project_data_dirs(index)
}

// Adapter contract. File-per-chat stores: `list(root)` and either
// `read(path, stamp, prev) -> FileRead` (incremental JSONL) or
// `read(path, stamp) -> Option<ChatEntry>` (parsed whole). Database and
// index stores: `read_store(root) -> Vec<ChatEntry>`. Every module has
// `classify(parts)` over the path components below the root.

pub(crate) struct ListedRoot {
    pub files: Vec<PathBuf>,
    /// Existing subdirectories under `<root>/<project>/` for Claude Code, allowing `scan_root`
    /// to skip `stat` on absent `<session>/custom-title.json` sidecars.
    pub sidecar_dirs: Option<HashSet<PathBuf>>,
}

pub(crate) fn list_root(kind: AdapterKind, root: &Path) -> io::Result<ListedRoot> {
    if kind == AdapterKind::ClaudeCode {
        let (files, sidecar_dirs) = claude::list_with_sidecar_dirs(root)?;
        return Ok(ListedRoot { files, sidecar_dirs: Some(sidecar_dirs) });
    }
    Ok(ListedRoot { files: list_files(kind, root)?, sidecar_dirs: None })
}

pub(crate) fn list_files(kind: AdapterKind, root: &Path) -> io::Result<Vec<PathBuf>> {
    match kind {
        AdapterKind::ClaudeCode => claude::list(root),
        AdapterKind::Codex => codex::list(root),
        AdapterKind::Pi => pi::list(root),
        AdapterKind::Gemini => gemini::list(root),
        AdapterKind::CursorAgent => cursor::list(root),
        AdapterKind::Amp => amp::list(root),
        AdapterKind::QwenCode => qwen::list(root),
        AdapterKind::CopilotCli => copilot::list(root),
        AdapterKind::Grok => grok::list(root),
        AdapterKind::KimiCli => kimi::list_cli(root),
        AdapterKind::KimiCode => kimi::list_code(root),
        AdapterKind::Droid => droid::list(root),
        AdapterKind::Auggie => auggie::list(root),
        AdapterKind::OpenHands => openhands::list(root),
        AdapterKind::OpenCode
        | AdapterKind::Kilo
        | AdapterKind::GrokCli
        | AdapterKind::Goose
        | AdapterKind::Cline
        | AdapterKind::RooCode
        | AdapterKind::KiloCode
        | AdapterKind::Crush
        | AdapterKind::Continue
        | AdapterKind::Muse
        | AdapterKind::Antigravity => Ok(Vec::new()),
    }
}

/// The inputs of a `kind` read of `path` beside the file itself, when they are all known.
enum ReadInputs {
    /// The read takes from other files too (a session folder, a workspace file): always read.
    Unknown,
    /// The read takes from the file alone.
    File,
    /// The file and this one other file.
    FileAnd(PathBuf),
}

fn read_inputs(kind: AdapterKind, path: &Path) -> ReadInputs {
    match kind {
        AdapterKind::ClaudeCode => {
            claude::sidecar_path(path).map_or(ReadInputs::File, ReadInputs::FileAnd)
        }
        AdapterKind::Codex | AdapterKind::Pi => ReadInputs::File,
        _ => ReadInputs::Unknown,
    }
}

/// Reads one session file. A file whose stamp (device, inode, size, mtime) and other input are
/// as `prev` recorded them is not opened: its kept read is the answer. A rescan of an unchanged
/// store (the daemon's start after its cache, a watcher's lost-events rescan) is then a stat per
/// file, where it read every transcript's head and tail windows again (64 KiB each).
pub(crate) fn read_file(
    kind: AdapterKind,
    path: &Path,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    read_file_with_event(kind, path, prev, false)
}

/// An explicit file event is authoritative even when the filesystem's timestamp did not
/// advance. Keep incremental append state, but refold equal-size rewrites past the head print.
pub(crate) fn read_changed_file(
    kind: AdapterKind,
    path: &Path,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    read_file_with_event(kind, path, prev, true)
}

/// Reads one session file whose [`FileStamp`] was already fetched by `scan_root`, avoiding a
/// second `stat` syscall per file and skipping `stat` on sidecars whose directory was absent.
pub(crate) fn read_file_stamped(
    kind: AdapterKind,
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
    sidecar_dirs: Option<&HashSet<PathBuf>>,
) -> io::Result<FileRead> {
    read_file_inner(kind, path, stamp, prev, false, sidecar_dirs)
}

fn read_file_with_event(
    kind: AdapterKind,
    path: &Path,
    prev: Option<&FileState>,
    changed: bool,
) -> io::Result<FileRead> {
    let metadata = fs::metadata(path)?;
    if !metadata.is_file() {
        // No session file remains at this path. Do not open directories, FIFOs, or devices:
        // an explicit event removes their cached entry without blocking on a special file.
        return Err(io::Error::new(io::ErrorKind::NotFound, "not a regular session file"));
    }
    let stamp = FileStamp::of(&metadata);
    read_file_inner(kind, path, stamp, prev, changed, None)
}

fn read_file_inner(
    kind: AdapterKind,
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
    changed: bool,
    sidecar_dirs: Option<&HashSet<PathBuf>>,
) -> io::Result<FileRead> {
    let changed_prev = if changed {
        prev.cloned().map(|mut prev| {
            prev.kept = None;
            if stamp.size <= prev.stamp.size {
                prev.head = None;
            }
            prev
        })
    } else {
        None
    };
    let prev = if changed { changed_prev.as_ref() } else { prev };
    let side = match read_inputs(kind, path) {
        ReadInputs::Unknown => None,
        ReadInputs::File => Some(None),
        ReadInputs::FileAnd(other) => {
            if sidecar_dirs
                .is_some_and(|dirs| other.parent().is_some_and(|dir| !dirs.contains(dir)))
            {
                Some(None)
            } else {
                Some(fs::metadata(other).ok().map(|meta| FileStamp::of(&meta)))
            }
        }
    };
    if let (Some(side), Some(prev)) = (side, prev)
        && prev.stamp == stamp
        && let Some(kept) = prev.kept.as_ref().filter(|kept| kept.side == side)
    {
        return Ok(FileRead { entry: kept.entry.clone(), state: prev.clone() });
    }
    let check_sidecar = !matches!(side, Some(None));
    let mut read = read_uncached(kind, path, stamp, prev, check_sidecar)?;
    if let Some(side) = side {
        read.state.kept = Some(KeptRead { entry: read.entry.clone(), side });
    }
    Ok(read)
}

fn read_uncached(
    kind: AdapterKind,
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
    check_sidecar: bool,
) -> io::Result<FileRead> {
    match kind {
        AdapterKind::ClaudeCode => claude::read(path, stamp, prev, check_sidecar),
        AdapterKind::Codex => codex::read(path, stamp, prev),
        AdapterKind::Pi => pi::read(path, stamp, prev),
        AdapterKind::Gemini => whole(gemini::read(path, stamp), stamp),
        AdapterKind::CursorAgent => whole(cursor::read(path, stamp), stamp),
        AdapterKind::Amp => whole(amp::read(path, stamp), stamp),
        AdapterKind::QwenCode => qwen::read(path, stamp, prev),
        AdapterKind::CopilotCli => copilot::read(path, stamp, prev),
        AdapterKind::Grok => whole(grok::read(path, stamp), stamp),
        AdapterKind::KimiCli => kimi::read_cli(path, stamp, prev),
        AdapterKind::KimiCode => whole(kimi::read_code(path, stamp), stamp),
        AdapterKind::Droid => droid::read(path, stamp, prev),
        AdapterKind::Auggie => whole(auggie::read(path, stamp), stamp),
        AdapterKind::OpenHands => whole(openhands::read(path, stamp), stamp),
        AdapterKind::OpenCode
        | AdapterKind::Kilo
        | AdapterKind::GrokCli
        | AdapterKind::Goose
        | AdapterKind::Cline
        | AdapterKind::RooCode
        | AdapterKind::KiloCode
        | AdapterKind::Crush
        | AdapterKind::Continue
        | AdapterKind::Muse
        | AdapterKind::Antigravity => {
            Err(io::Error::new(io::ErrorKind::InvalidInput, "a database or index store"))
        }
    }
}

/// Some(entries) when `root` is a database store (Codex with a state DB,
/// OpenCode); None to scan session files instead.
pub(crate) fn read_store(kind: AdapterKind, root: &Path) -> io::Result<Option<Vec<ChatEntry>>> {
    let entries = match kind {
        AdapterKind::Codex => return codex::read_store(root),
        AdapterKind::OpenCode => opencode::read_store(root, opencode::Flavor::OpenCode)?,
        AdapterKind::Kilo => opencode::read_store(root, opencode::Flavor::Kilo)?,
        AdapterKind::GrokCli => grok_cli::read_store(root)?,
        AdapterKind::Goose => goose::read_store(root)?,
        AdapterKind::Cline | AdapterKind::RooCode | AdapterKind::KiloCode => {
            vscode_tasks::read_store(kind, root)?
        }
        AdapterKind::Crush => crush::read_store(root)?,
        AdapterKind::Continue => continue_dev::read_store(root)?,
        AdapterKind::Muse => muse::read_store(root)?,
        AdapterKind::Antigravity => antigravity::read_store(root)?,
        _ => return Ok(None),
    };
    Ok(Some(entries))
}

/// Root-level data applied after the file reads: Codex session index
/// names, Kimi folders from the work-dir index, Claude's pre-JSONL SQLite
/// store and Claude desktop's session titles, Gemini chats that only
/// `logs.json` remembers.
pub(crate) fn finish_scan(kind: AdapterKind, root: &Path, entries: &mut Vec<ChatEntry>) {
    match kind {
        AdapterKind::Codex => codex::apply_session_index(root, entries),
        AdapterKind::KimiCli => kimi::finish_cli(root, entries),
        AdapterKind::KimiCode => kimi::finish_code(root, entries),
        AdapterKind::ClaudeCode => {
            claude::add_legacy_store(root, entries);
            claude_desktop::apply(root, entries);
        }
        AdapterKind::Gemini | AdapterKind::QwenCode => {
            gemini::add_logged_sessions(kind, root, entries);
        }
        _ => {}
    }
}

/// The root-level data one re-read session file needs (a watcher event):
/// names and folders from root indexes, never whole-root additions.
pub(crate) fn finish_file(kind: AdapterKind, root: &Path, entries: &mut Vec<ChatEntry>) {
    match kind {
        AdapterKind::Codex => codex::apply_session_index(root, entries),
        AdapterKind::KimiCli => kimi::finish_cli(root, entries),
        AdapterKind::KimiCode => kimi::finish_code(root, entries),
        AdapterKind::ClaudeCode => claude_desktop::apply(root, entries),
        _ => {}
    }
}

/// What a changed path under a root means to the index.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PathRole {
    /// One chat's file: read it (incrementally) or drop it when gone.
    Session,
    /// A store-wide file (state DB, WAL, session index): scan the root again.
    Store,
    /// Not chat data (subagents, caches, blobs).
    Ignore,
}

pub fn classify_path(kind: AdapterKind, root: &Path, path: &Path) -> PathRole {
    let Ok(rel) = path.strip_prefix(root) else { return PathRole::Ignore };
    let parts: Vec<&str> = rel.iter().filter_map(|part| part.to_str()).collect();
    if parts.is_empty() {
        return PathRole::Ignore;
    }
    // SQLite's shared-memory index changes when a reader (this index
    // included) opens or reads a WAL database; it never holds chat data.
    // Treating it as a store change made every scan trigger the next one.
    if parts.last().is_some_and(|name| name.ends_with("-shm")) {
        return PathRole::Ignore;
    }
    match kind {
        AdapterKind::ClaudeCode => claude::classify(&parts),
        AdapterKind::Codex => codex::classify(&parts),
        AdapterKind::OpenCode => opencode::classify(&parts, opencode::Flavor::OpenCode),
        AdapterKind::Kilo => opencode::classify(&parts, opencode::Flavor::Kilo),
        AdapterKind::Pi => pi::classify(&parts),
        AdapterKind::Gemini => gemini::classify(&parts),
        AdapterKind::CursorAgent => cursor::classify(&parts),
        AdapterKind::Amp => amp::classify(&parts),
        AdapterKind::QwenCode => qwen::classify(&parts),
        AdapterKind::CopilotCli => copilot::classify(&parts),
        AdapterKind::Grok => grok::classify(&parts),
        AdapterKind::GrokCli => grok_cli::classify(&parts),
        AdapterKind::KimiCli => kimi::classify_cli(&parts),
        AdapterKind::KimiCode => kimi::classify_code(&parts),
        AdapterKind::Goose => goose::classify(&parts),
        AdapterKind::Droid => droid::classify(&parts),
        AdapterKind::Cline | AdapterKind::RooCode | AdapterKind::KiloCode => {
            vscode_tasks::classify(&parts)
        }
        AdapterKind::Crush => crush::classify(&parts),
        AdapterKind::Auggie => auggie::classify(&parts),
        AdapterKind::Continue => continue_dev::classify(&parts),
        AdapterKind::OpenHands => openhands::classify(&parts),
        AdapterKind::Muse => muse::classify(&parts),
        AdapterKind::Antigravity => antigravity::classify(&parts),
    }
}

/// The folders of a `kind` root that hold its session files, when the root holds other busy
/// files beside them: a watcher watches these folders whole and the root's own entries and
/// store files ([`classify_path`]) one by one, so writes to the rest never reach it. `None`:
/// the root is watched whole. Codex's home holds its logs and databases (`logs_2.sqlite` and
/// its WAL, written several times a second by every running Codex), its history, shell
/// snapshots and caches beside `sessions/` and `archived_sessions/`.
pub fn session_folders(kind: AdapterKind) -> Option<&'static [&'static str]> {
    match kind {
        AdapterKind::Codex => Some(codex::SESSION_FOLDERS),
        _ => None,
    }
}

/// `Session` when `session` holds, else `Store` when `store` holds, else `Ignore`.
pub(crate) fn role(session: bool, store: bool) -> PathRole {
    if session {
        PathRole::Session
    } else if store {
        PathRole::Store
    } else {
        PathRole::Ignore
    }
}

/// State for a store whose files are parsed whole on each change.
fn whole(entry: io::Result<Option<ChatEntry>>, stamp: FileStamp) -> io::Result<FileRead> {
    Ok(FileRead {
        entry: entry?,
        state: FileState { stamp, offset: stamp.size, ..FileState::default() },
    })
}

/// Plain files with `extension` directly inside each subdirectory of `root`
/// (`<root>/<group>/<file>`), the layout Claude Code and Pi share.
fn files_one_level_down(root: &Path, keep: impl Fn(&str) -> bool) -> io::Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    for group in fs::read_dir(root)?.flatten() {
        if !group.file_type().is_ok_and(|kind| kind.is_dir()) {
            continue;
        }
        let Ok(children) = fs::read_dir(group.path()) else { continue };
        for child in children.flatten() {
            let name = child.file_name();
            if child.file_type().is_ok_and(|kind| kind.is_file())
                && name.to_str().is_some_and(&keep)
            {
                out.push(child.path());
            }
        }
    }
    Ok(out)
}

fn file_stem(path: &Path) -> Option<String> {
    path.file_stem().and_then(|stem| stem.to_str()).map(str::to_owned)
}

fn argv(parts: &[&str]) -> Vec<String> {
    parts.iter().map(|part| (*part).to_owned()).collect()
}

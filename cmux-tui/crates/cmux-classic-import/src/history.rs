//! A classic terminal's own shell history (classic cmux#13766).
//!
//! Classic gives every terminal its own history file, which its shell
//! integration fills next to the global `HISTFILE` and reads back on top of it
//! when the terminal starts again, so Up recalls what was typed in that
//! terminal first. The file is named for the terminal's surface (= panel) id
//! and lives in one folder for every classic channel:
//! `~/Library/Application Support/cmux/terminal-history/surface-<UUID>.history`
//! (classic `TerminalSurface.terminalHistoryFileURL`, the UUID upper case).
//! The import hands a migrated terminal its classic panel id; the daemon reads
//! that file once, through [`read`], into the new terminal's own history file.
//! Classic's file is only read, never changed.

use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

/// The most of a classic history file the import reads: its newest bytes.
pub const MAX_HISTORY_BYTES: u64 = 1024 * 1024;

/// Classic's per-terminal history folder under `home`.
pub fn directory(home: &Path) -> PathBuf {
    home.join("Library").join("Application Support").join("cmux").join("terminal-history")
}

/// Classic's history file for panel `panel_id` under `home`; none when the id
/// is not a UUID (it is never a path).
pub fn file(home: &Path, panel_id: &str) -> Option<PathBuf> {
    let id = panel_id.to_uppercase();
    is_uuid(&id).then(|| directory(home).join(format!("surface-{id}.history")))
}

/// The lines of panel `panel_id`'s classic history file, at most
/// [`MAX_HISTORY_BYTES`] of its end (cut at a line start); none when there
/// is no such regular file (a link is not followed) or it holds nothing.
pub fn read(home: &Path, panel_id: &str) -> Option<Vec<u8>> {
    let path = file(home, panel_id)?;
    let metadata = fs::symlink_metadata(&path).ok()?;
    if !metadata.file_type().is_file() {
        return None;
    }
    let mut handle = fs::File::open(&path).ok()?;
    let length = handle.metadata().ok()?.len();
    let start = length.saturating_sub(MAX_HISTORY_BYTES);
    handle.seek(SeekFrom::Start(start)).ok()?;
    let mut bytes = Vec::new();
    handle.take(MAX_HISTORY_BYTES).read_to_end(&mut bytes).ok()?;
    if start > 0 {
        // The first line was cut: it starts after the first line break.
        let at = bytes.iter().position(|byte| *byte == b'\n')?;
        bytes.drain(..=at);
    }
    if !bytes.is_empty() && bytes.last() != Some(&b'\n') {
        bytes.push(b'\n');
    }
    (!bytes.is_empty()).then_some(bytes)
}

/// `8-4-4-4-12` hexadecimal digits.
fn is_uuid(text: &str) -> bool {
    let groups: Vec<&str> = text.split('-').collect();
    groups.len() == 5
        && groups.iter().zip([8, 4, 4, 4, 12]).all(|(group, length)| {
            group.len() == length && group.bytes().all(|byte| byte.is_ascii_hexdigit())
        })
}

#[cfg(test)]
#[path = "history_tests.rs"]
mod tests;

//! The folders of skill files agents get as plugins, under `<ACPMUX_HOME>/agent-tools/`: cmux's own
//! (`agent_tools::materialize`) and the person's (`agent_guidance::materialize_user_plugin`). Each
//! is named after a hash of all its files and written the first time a session needs it, while that
//! session's start waits.
//!
//! The files are copies of what the daemon holds in memory, so none is synced: one sync per file,
//! about 20 in a row for each folder, held the first session after an update for as long as a busy
//! disk took to answer them all. What a power loss leaves behind (a missing, empty or cut file, or zeros in
//! one) is found by reading the folder before it is used, and the folder is written again. A file
//! that somebody changed by hand stays as it is.

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

/// Held while a folder is put in place: a session that repairs a damaged one moves it away first,
/// and another that looked in between found none.
static PLACING: Mutex<()> = Mutex::new(());

/// The folder under `state_dir` holding every one of `files` (path inside the folder, bytes),
/// named `prefix` and a hash of them all: other files are another folder, so one that sessions
/// read is only ever replaced when it is damaged. It is written aside and renamed, so a reader
/// never sees half of it.
pub(crate) fn install(
    state_dir: &Path,
    prefix: &str,
    files: &[(String, Vec<u8>)],
) -> anyhow::Result<PathBuf> {
    let dir = state_dir.join(format!("{prefix}{}", hash_of(files)));
    if whole(&dir, files) {
        return Ok(dir);
    }
    // Written through the folder this daemon holds (`home_fs`): a home replaced after the check
    // never gets the plugin.
    crate::config::refuse_lost_home(state_dir)?;
    crate::home_fs::create_dir_all(state_dir, 0o777)?;
    let tmp = state_dir.join(format!(".tmp-{}", uuid::Uuid::now_v7()));
    let placed = write_all(&tmp, files).and_then(|()| place(&tmp, &dir, files));
    if placed.is_err() || tmp.exists() {
        let _ = crate::home_fs::remove_dir_all(&tmp);
    }
    placed.map(|()| dir)
}

fn hash_of(files: &[(String, Vec<u8>)]) -> String {
    let mut all = Vec::new();
    for (path, bytes) in files {
        all.extend_from_slice(path.as_bytes());
        all.push(0);
        all.extend_from_slice(bytes);
        all.push(0);
    }
    let mut hash = crate::sha256::sha256_hex(&all);
    hash.truncate(16);
    hash
}

/// Whether `dir` has every one of `files` as it was written. A file somebody changed since counts
/// too: only what a power loss leaves is damage.
fn whole(dir: &Path, files: &[(String, Vec<u8>)]) -> bool {
    files.iter().all(|(path, bytes)| {
        std::fs::read(dir.join(path)).is_ok_and(|there| !lost_bytes(&there, bytes))
    })
}

/// Whether `there` is `written` with bytes missing: cut short, or zero where a block never reached
/// the disk.
fn lost_bytes(there: &[u8], written: &[u8]) -> bool {
    there != written
        && there.len() <= written.len()
        && there.iter().zip(written).all(|(there, written)| there == written || *there == 0)
}

fn write_all(tmp: &Path, files: &[(String, Vec<u8>)]) -> anyhow::Result<()> {
    for (path, bytes) in files {
        let file = tmp.join(path);
        if let Some(parent) = file.parent() {
            crate::home_fs::create_dir_all(parent, 0o777)?;
        }
        crate::home_fs::create_file(&file)?.write_all(bytes)?;
    }
    Ok(())
}

/// Renames `tmp` to `dir`. A folder already there is another session's copy of the same files, or
/// a damaged one, which is moved out of the way first.
fn place(tmp: &Path, dir: &Path, files: &[(String, Vec<u8>)]) -> anyhow::Result<()> {
    let _placing = PLACING.lock().unwrap_or_else(PoisonError::into_inner);
    let Err(error) = crate::home_fs::rename(tmp, dir) else { return Ok(()) };
    if whole(dir, files) {
        return Ok(());
    }
    if !dir.exists() {
        return Err(error.into());
    }
    let damaged = tmp.with_extension("damaged");
    crate::home_fs::rename(dir, &damaged)?;
    let placed = crate::home_fs::rename(tmp, dir);
    let _ = crate::home_fs::remove_dir_all(&damaged);
    match placed {
        Err(_) if whole(dir, files) => Ok(()),
        placed => Ok(placed?),
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "plugin_folder_tests.rs"]
mod tests;

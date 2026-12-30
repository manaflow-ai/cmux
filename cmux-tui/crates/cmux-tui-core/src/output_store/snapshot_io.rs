//! On-disk snapshot codec, header scanner, atomic writer, and pruning for the output store.
//!
//! File layout: `<terminal id>.snap` = `CMUXSNAP1\n` + one JSON line (`generation`,
//! `stream_end`, `cols`, `rows`, `written_at_ms`, optional `kept_lines`) + gzip replay bytes.

use std::collections::HashSet;
use std::fs;
use std::io::{self, Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::sync::PoisonError;

use serde::{Deserialize, Serialize};

use super::codec::{
    gzip_compress_into, gzip_decompress_into_bounded, open_create_in_dir, read_file_bounded,
};
use super::{OutputStore, PersistenceMode, PersistencePolicy};
use crate::Mux;
use crate::resource::TerminalPublicId;
use crate::workspace_registry::terminal_respawn_store::TerminalReplay;

pub(crate) const MAGIC: &[u8] = b"CMUXSNAP1\n";
pub(crate) const SUFFIX: &str = "snap";
/// The largest uncompressed replay one snapshot holds: the respawn seed's
/// own budget ([`crate::surface::SEED_REPLAY_MAX_BYTES`]), so a snapshot that
/// fills it still seeds the respawned terminal whole.
pub(crate) const MAX_SNAPSHOT_REPLAY_BYTES: usize = crate::surface::SEED_REPLAY_MAX_BYTES;
/// A snapshot file larger than this is not read back (corrupt or foreign).
const MAX_SNAPSHOT_FILE_BYTES: u64 = 16 * 1024 * 1024;
/// Maximum header line length (excluding `MAGIC`) accepted by `read_header_bytes`.
const MAX_HEADER_BYTES: usize = 4096;

/// Typed zero-DOM snapshot header line.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub(super) struct SnapshotHeader {
    pub(super) generation: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) stream_end: Option<u64>,
    pub(super) cols: u16,
    pub(super) rows: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) written_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) kept_lines: Option<usize>,
}

/// Borrowed snapshot header for zero-allocation serialization in `write`.
#[derive(Serialize)]
struct SnapshotHeaderRef<'a> {
    generation: &'a str,
    stream_end: u64,
    cols: u16,
    rows: u16,
    written_at_ms: u64,
}

/// Remove terminal `terminal_id`'s snapshot (an incognito terminal).
pub(super) fn remove(directory: &Path, terminal_id: &TerminalPublicId) {
    let _ = fs::remove_file(path(directory, terminal_id));
}

pub(super) fn path(directory: &Path, terminal_id: &TerminalPublicId) -> PathBuf {
    directory.join(format!("{}.{SUFFIX}", terminal_id.as_str()))
}

pub(super) fn write(
    directory: &Path,
    terminal_id: &TerminalPublicId,
    generation: &str,
    stream_end: u64,
    cols: u16,
    rows: u16,
    replay: &[u8],
) -> anyhow::Result<()> {
    let header = SnapshotHeaderRef {
        generation,
        stream_end,
        cols,
        rows,
        written_at_ms: crate::workspace_registry::unix_epoch_ms().unwrap_or(0),
    };
    write_serialized_header(directory, terminal_id, &header, replay)
}

pub(super) fn write_with_header(
    directory: &Path,
    terminal_id: &TerminalPublicId,
    header: &SnapshotHeader,
    replay: &[u8],
) -> anyhow::Result<()> {
    write_serialized_header(directory, terminal_id, header, replay)
}

fn write_serialized_header<H: Serialize>(
    directory: &Path,
    terminal_id: &TerminalPublicId,
    header: &H,
    replay: &[u8],
) -> anyhow::Result<()> {
    let mut payload = Vec::with_capacity(
        MAGIC.len().saturating_add(160).saturating_add(replay.len().min(64 * 1024)),
    );
    payload.extend_from_slice(MAGIC);
    serde_json::to_writer(&mut payload, header)?;
    payload.push(b'\n');
    gzip_compress_into(replay, &mut payload)?;

    let target = path(directory, terminal_id);
    let staged = target.with_extension(format!("{SUFFIX}.tmp"));
    {
        let mut file = open_create_in_dir(directory, || fs::File::create(&staged))?;
        file.write_all(&payload)?;
        file.sync_all()?;
    }
    fs::rename(&staged, &target)?;
    // A power loss before the directory entry lands would leave the rename
    // undone; the tail is removed only after this returns, so a power loss
    // must not bring back the old snapshot without its tail.
    fs::File::open(directory)?.sync_all()?;
    Ok(())
}

#[cfg(test)]
thread_local! {
    /// What the calling thread read from the store's directory: (lists of the directory through [`list`], reads
    /// of a snapshot header). The count tests of the start read it: counts, no clock.
    pub(super) static DISK_READS: std::cell::Cell<(usize, usize)> = const { std::cell::Cell::new((0, 0)) };
}

/// The entries of the store's directory, for a pass over the snapshot files.
pub(super) fn list(directory: &Path) -> io::Result<fs::ReadDir> {
    #[cfg(test)]
    DISK_READS.with(|reads| {
        let (lists, headers) = reads.get();
        reads.set((lists.saturating_add(1), headers));
    });
    fs::read_dir(directory)
}

/// Reads the header JSON line into a caller-provided stack buffer (1 `read` syscall on the
/// steady-state path; zero `BufReader` 8 KiB heap allocation and zero line `Vec`).
fn read_header_line<'a>(
    file: &Path,
    buf: &'a mut [u8; MAGIC.len() + MAX_HEADER_BYTES],
) -> Option<&'a [u8]> {
    #[cfg(test)]
    DISK_READS.with(|reads| {
        let (lists, headers) = reads.get();
        reads.set((lists, headers.saturating_add(1)));
    });
    let mut handle = fs::File::open(file).ok()?;
    let mut filled = 0_usize;
    while filled < buf.len() {
        let dst = buf.get_mut(filled..)?;
        let n = handle.read(dst).ok()?;
        if n == 0 {
            break;
        }
        let prev = filled;
        filled = filled.saturating_add(n);
        if filled >= MAGIC.len() {
            if buf.get(..MAGIC.len()) != Some(MAGIC) {
                return None;
            }
            let scan_from = prev.max(MAGIC.len());
            if let Some(rel) = buf
                .get(scan_from..filled)
                .and_then(|chunk| memchr::memchr(b'\n', chunk))
            {
                let newline = scan_from.saturating_add(rel);
                return buf.get(MAGIC.len()..newline);
            }
        }
    }
    None
}

/// The typed header line of a snapshot file (zero `serde_json::Value` DOM).
pub(super) fn read_header_typed(file: &Path) -> Option<SnapshotHeader> {
    let mut buf = [0_u8; MAGIC.len() + MAX_HEADER_BYTES];
    let line = read_header_line(file, &mut buf)?;
    serde_json::from_slice(line).ok()
}

/// Test-only JSON DOM view of the header line (used by `parked_trim_tests.rs`).
#[cfg(test)]
pub(super) fn read_header(file: &Path) -> Option<serde_json::Value> {
    let mut buf = [0_u8; MAGIC.len() + MAX_HEADER_BYTES];
    let line = read_header_line(file, &mut buf)?;
    serde_json::from_slice(line).ok()
}

/// One snapshot file as [`scan`] read it: its terminal and its typed header.
#[derive(Debug)]
pub(super) struct Scanned {
    pub(super) terminal_id: TerminalPublicId,
    pub(super) header: SnapshotHeader,
    entry: fs::DirEntry,
}

impl Scanned {
    /// The size of the file on disk.
    pub(super) fn bytes(&self) -> Option<u64> {
        Some(self.entry.metadata().ok()?.len())
    }
}

/// One list of the directory and one read of the header of each snapshot file whose terminal is `wanted`. A
/// file with no readable header is not in it. The count: the entries of the directory that the list gave.
pub(super) fn scan(
    directory: &Path,
    wanted: impl Fn(&TerminalPublicId) -> bool,
) -> (usize, Vec<Scanned>) {
    let Ok(entries) = list(directory) else { return (0, Vec::new()) };
    let mut listed = 0_usize;
    let scanned = entries
        .flatten()
        .inspect(|_| listed = listed.saturating_add(1))
        .filter_map(|entry| {
            let path = entry.path();
            (path.extension()? == SUFFIX).then_some(())?;
            let terminal_id = TerminalPublicId::parse(path.file_stem()?.to_str()?).ok()?;
            wanted(&terminal_id).then_some(())?;
            let header = read_header_typed(&path)?;
            Some(Scanned { terminal_id, header, entry })
        })
        .collect();
    (listed, scanned)
}

/// Reads both the typed header and the decompressed replay in a single open+fstat+read pass.
pub(super) fn read_with_header(
    directory: &Path,
    terminal_id: &TerminalPublicId,
) -> Option<(SnapshotHeader, TerminalReplay)> {
    let file = path(directory, terminal_id);
    let contents = read_file_bounded(&file, MAX_SNAPSHOT_FILE_BYTES)?;
    let rest = contents.strip_prefix(MAGIC)?;
    let newline = memchr::memchr(b'\n', rest)?;
    let header_bytes = rest.get(..newline)?;
    let body = rest.get(newline.saturating_add(1)..)?;
    let header: SnapshotHeader = serde_json::from_slice(header_bytes).ok()?;
    let mut bytes = Vec::new();
    if !gzip_decompress_into_bounded(body, MAX_SNAPSHOT_REPLAY_BYTES, &mut bytes)
        || bytes.is_empty()
    {
        return None;
    }
    let replay = TerminalReplay { cols: header.cols, rows: header.rows, bytes };
    Some((header, replay))
}

/// The terminal's last snapshot, the generation it belongs to and the stream
/// offset it ends at (`None` in a file written before it was recorded),
/// `None` when absent or unreadable.
pub(super) fn read(
    directory: &Path,
    terminal_id: &TerminalPublicId,
) -> Option<(TerminalReplay, String, Option<u64>)> {
    let (header, replay) = read_with_header(directory, terminal_id)?;
    Some((replay, header.generation, header.stream_end))
}

/// The writer's prune (a mode change, a forgotten terminal, once a day): [`remove_unowned`], then the parked trim.
pub(super) fn prune(mux: &Mux, store: &OutputStore, policy: PersistencePolicy) {
    let Some(directory) = store.directory() else { return };
    let Some(parked) = remove_unowned(mux, store, directory, policy) else { return };
    let now_ms = crate::workspace_registry::unix_epoch_ms().unwrap_or(0);
    super::parked_trim::run(
        directory,
        &parked,
        now_ms,
        policy.parked_max_total_bytes,
        policy.min_free_disk_bytes,
    );
}

/// Removes the saved shell states (`crate::shell_state`) of terminals no
/// longer in the session: a closed tab's, and any a crash left behind.
fn remove_unowned_shell_states(mux: &Mux, live: &HashSet<TerminalPublicId>) {
    let Some(dir) = mux.shell_state_dir() else { return };
    let removed = dir.remove_unowned(live);
    if removed > 0 {
        eprintln!(
            "cmux-tui: removed {removed} shell-state file(s) of terminals that left the session"
        );
    }
}

/// Remove files the policy does not allow: everything in memory mode, and
/// the files of terminals that are no longer in the session otherwise.
/// Returns the parked terminals of the session, for the parked trim; `None`
/// when no trim follows (memory mode, a directory or a registry that cannot
/// be read).
pub(super) fn remove_unowned(
    mux: &Mux,
    store: &OutputStore,
    directory: &Path,
    policy: PersistencePolicy,
) -> Option<HashSet<TerminalPublicId>> {
    let entries = list(directory).ok()?;
    if policy.mode == PersistenceMode::Memory {
        let mut removed = 0_usize;
        for entry in entries.flatten() {
            let path = entry.path();
            let is_dir = entry.file_type().map_or_else(|_| path.is_dir(), |ft| ft.is_dir());
            let result = if is_dir { fs::remove_dir_all(&path) } else { fs::remove_file(&path) };
            removed = removed.saturating_add(usize::from(result.is_ok()));
        }
        store.full.forget_all();
        if removed > 0 {
            eprintln!(
                "cmux-tui: terminal output store removed {removed} file(s): \
                 terminal.persistence.mode is memory"
            );
        }
        // Shell state is not screen output: memory mode keeps a parked tab's.
        if let Ok(live) = mux
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .live_terminal_public_ids()
        {
            remove_unowned_shell_states(mux, &live);
        }
        return None;
    }
    let live = mux
        .workspace_registry
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .live_terminal_public_ids()
        .ok()?;
    remove_unowned_shell_states(mux, &live);
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        let id = name.split('.').next().unwrap_or_default();
        let Ok(terminal_id) = TerminalPublicId::parse(id) else { continue };
        if live.contains(&terminal_id) {
            continue;
        }
        let path = entry.path();
        let is_dir = entry.file_type().map_or_else(|_| path.is_dir(), |ft| ft.is_dir());
        let _ = if is_dir { fs::remove_dir_all(&path) } else { fs::remove_file(&path) };
        store.full.forget(directory, &terminal_id);
    }
    if policy.mode != PersistenceMode::Full {
        super::segments::remove_all(directory);
        store.full.forget_all();
    }
    // Parked: a kept tab and no running shell (after a daemon restart too).
    Some(mux.parked_terminal_ids(live))
}

/// Delete the oldest files with `suffix` until their total is at most `cap`.
pub(super) fn enforce_total(directory: &Path, suffix: &str, cap: u64) {
    let Ok(entries) = fs::read_dir(directory) else { return };
    let mut files = entries
        .flatten()
        .filter(|entry| entry.path().extension().is_some_and(|extension| extension == suffix))
        .filter_map(|entry| {
            let metadata = entry.metadata().ok()?;
            Some((metadata.modified().ok()?, metadata.len(), entry.path()))
        })
        .collect::<Vec<_>>();
    let mut total = files.iter().map(|(_, len, _)| len).sum::<u64>();
    if total <= cap {
        return;
    }
    files.sort();
    for (_, len, path) in files {
        if total <= cap {
            break;
        }
        if fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(len);
        }
    }
}

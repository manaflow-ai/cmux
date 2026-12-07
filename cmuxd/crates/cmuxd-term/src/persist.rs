//! Durable per-terminal screen replay, scrollback, CWD, title, and geometry persistence.
//!
//! Saves bounded VT replay bytes (`<state_dir>/terminals/<id>.vt`) plus metadata JSON
//! (`<state_dir>/terminals/<id>.json`) atomically on shutdown and periodic checkpoints,
//! and restores them into fresh `TerminalScreen` instances before spawning the shell PTY.

use crate::manager::{ManagedTerminal, TerminalManager, lock_unpoison};
use crate::screen::TerminalScreen;
use cmuxd_proto::TerminalId;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

/// Bounded per-terminal VT screen + scrollback snapshot budget (4 MiB).
pub const MAX_PERSIST_VT_BYTES: usize = 4 * 1024 * 1024;

/// Mode reset sequence matching `cmux-tui` (`terminal_respawn/launch.rs`):
/// saves restored cursor, leaves alt screen, resets SGR, shows cursor, disables
/// mouse tracking / bracketed paste / application cursor & keypad modes.
const MODE_RESET: &[u8] =
    b"\x1b7\x1b[?1049l\x1b[0m\x1b[?25h\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?2004l\x1b[?1l\x1b>";

/// Dim marker line rendered between restored history and the freshly respawned shell prompt.
const RESTORE_MARKER: &[u8] = b"\r\n\x1b[2m[session restored]\x1b[0m\r\n";

static TMP_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Serializable metadata saved beside each terminal's `.vt` screen replay file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PersistedTerminalMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub cols: u16,
    pub rows: u16,
    #[serde(default)]
    pub cell_width_px: u16,
    #[serde(default)]
    pub cell_height_px: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawn_command: Option<String>,
    #[serde(default)]
    pub saved_at_ms: u64,
}

/// Complete restore seed loaded from disk before respawning a persisted terminal.
#[derive(Debug, Clone)]
pub struct TerminalRestoreSeed {
    pub meta: PersistedTerminalMeta,
    pub vt_bytes: Vec<u8>,
}

/// Live terminal runtime metadata returned by `save_all_snapshots` for syncing `KernelState`.
#[derive(Debug, Clone)]
pub struct TerminalLiveSnapshot {
    pub terminal_id: TerminalId,
    pub cwd: Option<String>,
    pub title: Option<String>,
    pub cols: u16,
    pub rows: u16,
}

/// Dirty-tracking fingerprint so periodic checkpoints skip idle unchanged terminals.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PersistSig {
    pub(crate) output_seq: u64,
    pub(crate) cols: u16,
    pub(crate) rows: u16,
    pub(crate) cwd: Option<String>,
    pub(crate) title: Option<String>,
}

fn terminals_dir(state_dir: &Path) -> PathBuf {
    state_dir.join("terminals")
}

fn safe_stem(id: &TerminalId) -> String {
    id.as_str()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

fn meta_path(state_dir: &Path, id: &TerminalId) -> PathBuf {
    terminals_dir(state_dir).join(format!("{}.json", safe_stem(id)))
}

fn vt_path(state_dir: &Path, id: &TerminalId) -> PathBuf {
    terminals_dir(state_dir).join(format!("{}.vt", safe_stem(id)))
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn atomic_write_bytes(target: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = target
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "path has no parent"))?;
    fs::create_dir_all(parent)?;
    let name = target
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("term");
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = parent.join(format!(".{name}.{}.{seq}.tmp", std::process::id()));
    {
        let mut f = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&tmp)?;
        f.write_all(bytes)?;
        f.flush()?;
        f.sync_all()?;
    }
    #[cfg(windows)]
    if target.exists() {
        let _ = fs::remove_file(target);
    }
    fs::rename(&tmp, target)?;
    #[cfg(unix)]
    if let Ok(dir_f) = fs::File::open(parent) {
        let _ = dir_f.sync_all();
    }
    Ok(())
}

/// Load only persisted metadata (`cwd`, `title`, `cols`, `rows`) for a terminal.
pub fn load_persisted_meta(state_dir: &Path, id: &TerminalId) -> Option<PersistedTerminalMeta> {
    let bytes = fs::read(meta_path(state_dir, id)).ok()?;
    serde_json::from_slice::<PersistedTerminalMeta>(&bytes).ok()
}

/// Load persisted metadata AND bounded VT replay bytes for respawning a terminal.
pub fn load_persisted_restore(state_dir: &Path, id: &TerminalId) -> Option<TerminalRestoreSeed> {
    let meta = load_persisted_meta(state_dir, id)?;
    let vt_bytes = fs::read(vt_path(state_dir, id)).unwrap_or_default();
    let vt_bytes = if vt_bytes.len() > MAX_PERSIST_VT_BYTES {
        Vec::new()
    } else {
        vt_bytes
    };
    Some(TerminalRestoreSeed { meta, vt_bytes })
}

/// Delete persisted screen & metadata files when a terminal is explicitly closed.
pub fn remove_persisted_terminal(state_dir: &Path, id: &TerminalId) {
    let _ = fs::remove_file(meta_path(state_dir, id));
    let _ = fs::remove_file(vt_path(state_dir, id));
}

/// Seed a fresh `TerminalScreen` and `byte_ring` with persisted VT replay + mode reset
/// before starting the new shell PTY.
#[allow(clippy::too_many_arguments)]
pub(crate) fn apply_restore_seed(
    screen: &mut dyn TerminalScreen,
    byte_ring: &mut VecDeque<u8>,
    byte_ring_cap: usize,
    target_cols: u16,
    target_rows: u16,
    cell_w: u16,
    cell_h: u16,
    seed: &TerminalRestoreSeed,
) {
    if !seed.vt_bytes.is_empty() {
        let _ = screen.feed(&seed.vt_bytes);
        let _ = screen.take_pty_replies();
        let _ = screen.feed(MODE_RESET);
        let _ = screen.feed(RESTORE_MARKER);
        let _ = screen.take_pty_replies();

        let keep_len = seed.vt_bytes.len().min(byte_ring_cap);
        let start = seed.vt_bytes.len() - keep_len;
        byte_ring.extend(&seed.vt_bytes[start..]);
    }
    if screen.cols() != target_cols || screen.rows() != target_rows {
        let _ = screen.resize_with_pixels(target_cols, target_rows, cell_w, cell_h);
    }
    screen.seed_metadata(seed.meta.title.as_deref(), seed.meta.cwd.as_deref());
}

impl TerminalManager {
    /// Read a live terminal's current verified working directory: live OS foreground/shell
    /// CWD first (Darwin `PROC_PIDVNODEPATHINFO` / Linux `/proc/<pid>/cwd`), falling back to
    /// parsed OSC 7 CWD. Never returns unparsed URI schemes or missing directories.
    pub fn live_cwd(&self, id: &TerminalId) -> Option<String> {
        let sess = self.get(id).ok()?;
        if sess.inner.alive.load(Ordering::SeqCst)
            && let Some(fg) = lock_unpoison(&sess.inner.pty)
                .foreground_process()
                .foreground_cwd
            && let Some(clean) = crate::cwd::sanitize_cwd_candidate(&fg)
        {
            return Some(clean);
        }
        let osc_cwd = lock_unpoison(&sess.inner.screen).osc_state().cwd;
        osc_cwd.and_then(|c| crate::cwd::sanitize_cwd_candidate(&c))
    }

    /// Snapshot every live terminal's VT replay bytes, OS/OSC CWD, title, and grid size
    /// under `<state_dir>/terminals/`. When `only_dirty` is true, idle unchanged terminals
    /// are skipped to keep periodic checkpoints zero-overhead.
    pub fn save_all_snapshots(
        &self,
        state_dir: &Path,
        only_dirty: bool,
    ) -> Vec<TerminalLiveSnapshot> {
        let list: Vec<Arc<ManagedTerminal>> = {
            let map = lock_unpoison(&self.sessions);
            map.values().cloned().collect()
        };
        let mut results = Vec::with_capacity(list.len());
        for sess in list {
            if let Some(snap) = snapshot_one_session(&sess, state_dir, only_dirty) {
                results.push(snap);
            }
        }
        results
    }
}

fn snapshot_one_session(
    sess: &ManagedTerminal,
    state_dir: &Path,
    only_dirty: bool,
) -> Option<TerminalLiveSnapshot> {
    let alive = sess.inner.alive.load(Ordering::SeqCst);
    let output_seq = sess.inner.output_seq.load(Ordering::SeqCst);
    let cols = sess.inner.cols.load(Ordering::Relaxed).max(1);
    let rows = sess.inner.rows.load(Ordering::Relaxed).max(1);
    let (cell_w, cell_h) = *lock_unpoison(&sess.inner.cell_px);

    // Prefer OS-level live foreground/shell CWD (handles shells without OSC 7),
    // falling back to OSC 7 CWD if the process has already exited or OS probe failed.
    let fg_cwd = if alive {
        lock_unpoison(&sess.inner.pty)
            .foreground_process()
            .foreground_cwd
    } else {
        None
    };

    let (osc_cwd, title, sig_match, vt_bytes) = {
        let mut scr = lock_unpoison(&sess.inner.screen);
        let osc = scr.osc_state();
        let cwd = fg_cwd
            .as_ref()
            .filter(|p| Path::new(p).is_dir())
            .cloned()
            .or_else(|| osc.cwd.clone());
        let title = osc.title.clone();
        let sig = PersistSig {
            output_seq,
            cols,
            rows,
            cwd: cwd.clone(),
            title: title.clone(),
        };
        let already_saved =
            only_dirty && lock_unpoison(&sess.inner.last_persisted_sig).as_ref() == Some(&sig);
        if already_saved {
            return Some(TerminalLiveSnapshot {
                terminal_id: sess.id.clone(),
                cwd,
                title,
                cols,
                rows,
            });
        }
        let vt = scr.vt_replay_bytes(MAX_PERSIST_VT_BYTES);
        (cwd, title, sig, vt)
    };

    let meta = PersistedTerminalMeta {
        cwd: osc_cwd.clone(),
        title: title.clone(),
        cols,
        rows,
        cell_width_px: cell_w,
        cell_height_px: cell_h,
        spawn_command: sess.inner.spawn_command.clone(),
        saved_at_ms: now_ms(),
    };

    let mut ok = true;
    if !vt_bytes.is_empty() && atomic_write_bytes(&vt_path(state_dir, &sess.id), &vt_bytes).is_err()
    {
        ok = false;
    }
    if let Ok(json_bytes) = serde_json::to_vec(&meta) {
        if atomic_write_bytes(&meta_path(state_dir, &sess.id), &json_bytes).is_err() {
            ok = false;
        }
    } else {
        ok = false;
    }
    if ok {
        *lock_unpoison(&sess.inner.last_persisted_sig) = Some(sig_match);
    }

    Some(TerminalLiveSnapshot {
        terminal_id: sess.id.clone(),
        cwd: osc_cwd,
        title,
        cols,
        rows,
    })
}

//! Incremental `session-list-follow-v1` local cache for `acpmux ls`.
//!
//! When the daemon runs without the v2 `list` surface, every `acpmux ls` invocation falls back
//! to walking `_acpmux/sessions` page by page. On a busy daemon with thousands of rows that
//! transfers megabytes of JSON on every CLI call, even when the caller filters to a handful of
//! sessions (`--machine local`, `--name ...`, `--since ...`, `--live`).
//!
//! Instead, when the daemon advertises `session-list-follow-v1`, this module keeps a per-socket
//! snapshot on disk (`listEpoch`, `listSeq`, and the full row map) and refreshes it with
//! `_acpmux/watch {enabled: true, afterSeq, listEpoch}`: each subsequent `acpmux ls` transfers
//! only rows created, updated, or removed since the cached cursor. Cold starts and epoch resets
//! seed the cache with one paged walk bounded by a pre-walk cursor stamp plus a catch-up follow.

use std::collections::HashMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::ls::{ListBudget, bounded_step, request_bounded};
use super::ls_pages::{self, PAGE_ROWS, Pages, Plan, Step};
use crate::client::Client;
use crate::errors::{AppError, Code};
use crate::rpc::method;

/// Override the on-disk follow cache directory (empty string disables the cache).
pub(crate) const CACHE_DIR_ENV: &str = "ACPMUX_LS_CACHE_DIR";

const CACHE_VERSION: u32 = 1;
const FOLLOW_PAGES: usize = 16;

/// One `_acpmux/watch` call for stamping or incremental follow (`session-list-follow-v1`).
const FOLLOW_WATCH: &str = method::MUX_WATCH;
/// One `_acpmux/sessions` call for cold seed paging or a 1-row `usage: true` refresh trigger.
const FOLLOW_SESSIONS: &str = method::MUX_SESSIONS;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Serialize, Deserialize)]
struct DiskCache {
    version: u32,
    socket: String,
    #[serde(rename = "listEpoch")]
    list_epoch: String,
    #[serde(rename = "listSeq")]
    list_seq: u64,
    rows: Vec<Value>,
}

/// Key of a list row matching both `_acpmux/sessions` rows and follow `gone` entries:
/// `(peer_name_or_empty, session_id)`.
type RowKey = (String, String);

/// Reads the v1 session list: first through the incremental `session-list-follow-v1` cache when
/// `use_cache` is true, falling back cleanly to paged `list` (`_acpmux/sessions`) reads.
#[allow(clippy::too_many_arguments)]
pub(super) async fn read_v1(
    client: &Arc<Client>,
    is_daemon: bool,
    budget: Option<&ListBudget>,
    usage: bool,
    use_cache: bool,
    list: &'static str,
    params: Value,
    cursor: Option<String>,
    plan: Plan,
    mut step: impl FnMut(&Value) -> Step,
) -> Result<Pages> {
    if use_cache && let Some(pages) = try_read(client, is_daemon, budget, usage, &mut step).await? {
        return Ok(pages);
    }
    let fetch = |page: Value| {
        let client = client.clone();
        let budget = budget.cloned();
        async move { request_bounded(&client, list, page, budget.as_ref()).await }
    };
    match budget {
        Some(budget) => {
            crate::cli::slow_notice::noted(
                "the session list",
                bounded_step(budget, "read", ls_pages::read(params, cursor, plan, step, fetch)),
            )
            .await?
        }
        None => {
            crate::cli::slow_notice::noted(
                "the session list",
                ls_pages::read(params, cursor, plan, step, fetch),
            )
            .await
        }
    }
}

/// Reads the session list via the incremental `session-list-follow-v1` cache, applying `step`
/// over the newest-first sorted rows. Returns `Ok(None)` when the daemon lacks the capability,
/// no cache directory is available, or the follow protocol cannot complete (the caller then
/// falls back to paged `_acpmux/sessions`). Timeouts propagate so a wedged daemon is never masked.
pub(super) async fn try_read(
    client: &Arc<Client>,
    is_daemon: bool,
    budget: Option<&ListBudget>,
    usage: bool,
    step: impl FnMut(&Value) -> Step,
) -> Result<Option<Pages>> {
    if !client.daemon_lists(crate::hub::row_log::CAPABILITY) {
        return Ok(None);
    }
    let Some(dir) = cache_dir(is_daemon) else {
        return Ok(None);
    };
    try_read_in(client, &dir, budget, usage, step).await
}

/// [`try_read`] using an explicit cache directory (also exercised directly by tests).
pub(super) async fn try_read_in(
    client: &Arc<Client>,
    dir: &Path,
    budget: Option<&ListBudget>,
    usage: bool,
    step: impl FnMut(&Value) -> Step,
) -> Result<Option<Pages>> {
    let socket_str = client.socket().to_string_lossy().into_owned();
    let file = cache_file(dir, &socket_str);
    // When usage is requested (`--json`, `--wide`), ask the daemon to refresh its usage cache
    // via a 1-row projected page: any chat whose usage changed bumps `listSeq` in `row_log`, so
    // the follow right below brings those updated rows without transferring the whole list.
    if usage {
        let trigger = json!({"limit": 1, "usage": true, "fields": ["sessionId"]});
        match request_bounded(client, FOLLOW_SESSIONS, trigger, budget).await {
            Ok(_) => {}
            Err(e) if is_timeout(&e) => return Err(e),
            Err(_) => return Ok(None),
        }
    }

    if let Some((epoch, loaded_seq, mut rows)) = load_cache(&file, &socket_str) {
        match follow_into(client, budget, &epoch, loaded_seq, &mut rows).await {
            Ok(Some(final_seq)) => {
                if final_seq != loaded_seq {
                    save_cache(&file, &socket_str, &epoch, final_seq, &rows);
                }
                return Ok(Some(filter_rows(rows, step)));
            }
            Ok(None) => {}
            Err(e) if is_timeout(&e) => return Err(e),
            Err(_) => return Ok(None),
        }
    }

    // Cold cache or daemon reset: stamp the cursor before walking so any row that mutates while
    // pages are read is picked up by the catch-up follow right after.
    let stamp =
        match request_bounded(client, FOLLOW_WATCH, json!({"enabled": false, "limit": 1}), budget)
            .await
        {
            Ok(reply) => reply,
            Err(e) if is_timeout(&e) => return Err(e),
            Err(_) => return Ok(None),
        };
    let Some((epoch, start_seq)) = parse_position(&stamp) else {
        return Ok(None);
    };

    let fetch = |page: Value| {
        let client = client.clone();
        let budget = budget.cloned();
        async move { request_bounded(&client, FOLLOW_SESSIONS, page, budget.as_ref()).await }
    };
    let plan = Plan { size: PAGE_ROWS, want: None, one: false, exact: true };
    let walked = match budget {
        Some(budget) => {
            crate::cli::slow_notice::noted(
                "the session list",
                bounded_step(
                    budget,
                    "read",
                    ls_pages::read(json!({}), None, plan, |_| Step::Keep, fetch),
                ),
            )
            .await
        }
        None => Ok(crate::cli::slow_notice::noted(
            "the session list",
            ls_pages::read(json!({}), None, plan, |_| Step::Keep, fetch),
        )
        .await),
    };
    let walked = match walked {
        Ok(Ok(pages)) => pages,
        Ok(Err(e)) | Err(e) if is_timeout(&e) => return Err(e),
        Ok(Err(_)) | Err(_) => return Ok(None),
    };

    let mut rows: HashMap<RowKey, Value> = HashMap::with_capacity(walked.rows.len());
    for row in walked.rows {
        let Some(key) = row_key(&row) else { continue };
        let keep = match rows.get(&key) {
            None => true,
            Some(prev) => updated_at(&row) >= updated_at(prev),
        };
        if keep {
            rows.insert(key, row);
        }
    }

    match follow_into(client, budget, &epoch, start_seq, &mut rows).await {
        Ok(Some(final_seq)) => {
            save_cache(&file, &socket_str, &epoch, final_seq, &rows);
            Ok(Some(filter_rows(rows, step)))
        }
        Ok(None) => Ok(None),
        Err(e) if is_timeout(&e) => return Err(e),
        Err(_) => Ok(None),
    }
}

async fn follow_into(
    client: &Arc<Client>,
    budget: Option<&ListBudget>,
    epoch: &str,
    mut seq: u64,
    rows: &mut HashMap<RowKey, Value>,
) -> Result<Option<u64>> {
    for _ in 0..FOLLOW_PAGES {
        let params = json!({"enabled": true, "afterSeq": seq, "listEpoch": epoch});
        let reply = request_bounded(client, FOLLOW_WATCH, params, budget).await?;
        let Some((reply_epoch, reply_seq)) = parse_position(&reply) else {
            return Ok(None);
        };
        if reply.get("follow") != Some(&Value::Bool(true))
            || reply.get("reset") == Some(&Value::Bool(true))
            || reply_epoch != epoch
        {
            return Ok(None);
        }
        let Some(sessions) = reply.get("sessions").and_then(Value::as_array) else {
            return Ok(None);
        };
        if let Some(gone) = reply.get("gone").and_then(Value::as_array) {
            for item in gone {
                if let Some(key) = row_key(item) {
                    rows.remove(&key);
                }
            }
        }
        for row in sessions {
            if let Some(key) = row_key(row) {
                rows.insert(key, row.clone());
            }
        }
        seq = seq.max(reply_seq);
        if reply.get("more") != Some(&Value::Bool(true)) {
            return Ok(Some(seq));
        }
    }
    Ok(None)
}

fn filter_rows(rows: HashMap<RowKey, Value>, mut step: impl FnMut(&Value) -> Step) -> Pages {
    let mut sorted: Vec<Value> = rows.into_values().collect();
    crate::session_order::sort_session_summaries(&mut sorted);
    let mut kept = Vec::new();
    for row in sorted {
        match step(&row) {
            Step::Keep => kept.push(row),
            Step::Skip => {}
            Step::Stop => break,
        }
    }
    Pages { rows: kept, next: None }
}

fn cache_dir(is_daemon: bool) -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var(CACHE_DIR_ENV) {
        let trimmed = explicit.trim();
        return (!trimmed.is_empty()).then(|| PathBuf::from(trimmed));
    }
    if !is_daemon {
        return None;
    }
    if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed).join("acpmux").join("ls-follow"));
        }
    }
    let home = std::env::var_os("HOME")?;
    if home.is_empty() {
        return None;
    }
    Some(PathBuf::from(home).join(".cache").join("acpmux").join("ls-follow"))
}

fn cache_file(dir: &Path, socket: &str) -> PathBuf {
    dir.join(format!("{:016x}.json", fnv1a64(socket.as_bytes())))
}

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

fn load_cache(file: &Path, socket: &str) -> Option<(String, u64, HashMap<RowKey, Value>)> {
    let meta = std::fs::symlink_metadata(file).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o077 != 0 {
            return None;
        }
    }
    let bytes = std::fs::read(file).ok()?;
    let disk: DiskCache = serde_json::from_slice(&bytes).ok()?;
    if disk.version != CACHE_VERSION || disk.socket != socket || disk.list_epoch.is_empty() {
        return None;
    }
    let mut rows = HashMap::with_capacity(disk.rows.len());
    for row in disk.rows {
        if let Some(key) = row_key(&row) {
            rows.insert(key, row);
        }
    }
    Some((disk.list_epoch, disk.list_seq, rows))
}

fn save_cache(file: &Path, socket: &str, epoch: &str, seq: u64, rows: &HashMap<RowKey, Value>) {
    let Some(parent) = file.parent() else { return };
    if std::fs::create_dir_all(parent).is_err() {
        return;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
    }
    let disk = DiskCache {
        version: CACHE_VERSION,
        socket: socket.to_owned(),
        list_epoch: epoch.to_owned(),
        list_seq: seq,
        rows: rows.values().cloned().collect(),
    };
    let Ok(bytes) = serde_json::to_vec(&disk) else { return };
    let seq_id = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = parent.join(format!(".ls-follow-{}-{seq_id}.tmp", std::process::id()));
    let write_res = (|| -> std::io::Result<()> {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts.open(&tmp)?;
        f.write_all(&bytes)?;
        f.flush()?;
        Ok(())
    })();
    if write_res.is_err() || std::fs::rename(&tmp, file).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

fn parse_position(reply: &Value) -> Option<(String, u64)> {
    let epoch = reply.get("listEpoch").and_then(Value::as_str).filter(|e| !e.is_empty())?;
    let seq = reply.get("listSeq").and_then(Value::as_u64)?;
    Some((epoch.to_owned(), seq))
}

fn row_key(row: &Value) -> Option<RowKey> {
    let id = row.get("sessionId").and_then(Value::as_str).filter(|s| !s.is_empty())?;
    let peer = row.get("peer").and_then(Value::as_str).unwrap_or("");
    Some((peer.to_owned(), id.to_owned()))
}

fn updated_at(row: &Value) -> u64 {
    row.get("updatedAt").and_then(Value::as_u64).unwrap_or(0)
}

fn is_timeout(err: &anyhow::Error) -> bool {
    err.downcast_ref::<AppError>().is_some_and(|e| e.code == Code::Timeout)
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "ls_follow_cache_tests.rs"]
mod tests;

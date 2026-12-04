//! The fleet pause (leo-workspace `machines/fleet-pause.json`, `tools/fleet_pause.py`) as every
//! placement reads it: a host the pause keeps out of placed work is held like a registry hold,
//! so `_acpmux/place`, `session move --machine auto` (and a named target), the wake placer and
//! the rebalancer never send a chat there.
//!
//! Leo, 2026-12-03: "move to cloud and back i want to see what paths we're using cuz i dont think
//! we're properly doing a broker?". Before: only the lane placer read the pause, so a move
//! through acpmux could land a chat on a paused host. This is the first step of one
//! move broker: the daemon's own placement applies the same admission every route gets.
//!
//! Same rule as `fleet_pause.host_paused`: the pause is in force (`paused` true, an owner,
//! blocker and a `restart_at` with a number, a `deadline` still ahead) and lists the hosts still
//! running (`hosts`, globs on the name's first label, any case); every other host is paused. A
//! pause with no `hosts` list pauses no host. A file that is missing or cannot be read pauses
//! nothing, as the Python reader does.
//!
//! The file: `FLEET_PAUSE_FILE` when set; else, with `FLEET_REGISTRY` set, the `fleet-pause.json`
//! beside it (a test that gives its own registry reads no live pause); else the first that
//! exists of the ws-deploy slot (`~/.local/share/ws-sync/deploy/machines/fleet-pause.json`, the
//! newest main a green ws-check passed) and the leo-workspace checkout's.

use serde_json::Value;
use std::path::{Path, PathBuf};

/// Overrides where the pause is read.
pub const FILE_ENV: &str = "FLEET_PAUSE_FILE";
const NAME: &str = "fleet-pause.json";

/// The pause file this host reads (module docs), `None` when there is none.
pub fn path() -> Option<PathBuf> {
    let env = |k: &str| std::env::var_os(k).filter(|v| !v.is_empty()).map(PathBuf::from);
    if let Some(p) = env(FILE_ENV) {
        return Some(p);
    }
    // A unit test never reads the live pause (one that wants a pause sets FILE_ENV or reads its
    // own document), as `fleet_pause.load` skips it under unittest.
    if cfg!(test) {
        return None;
    }
    if let Some(registry) = env("FLEET_REGISTRY") {
        return registry.parent().map(|d| d.join(NAME));
    }
    let home = dirs::home_dir()?;
    [".local/share/ws-sync/deploy/machines", "Projects/leo-workspace/machines"]
        .iter()
        .map(|d| home.join(d).join(NAME))
        .find(|p| p.is_file())
}

/// The pause document at `path`, `None` when it is missing or is not a JSON object.
pub fn read(path: &Path) -> Option<Value> {
    let doc: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    doc.is_object().then_some(doc)
}

/// The pause this host reads now (`path`, `read`).
pub fn load() -> Option<Value> {
    read(&path()?)
}

/// Whether the pause `doc` is in force at `now_ms`: `paused`, its lease terms, a deadline ahead.
pub fn in_force(doc: &Value, now_ms: u64) -> bool {
    if doc.get("paused").and_then(Value::as_bool) != Some(true) {
        return false;
    }
    let text =
        |k: &str| doc.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
    let terms = text("owner").is_some()
        && text("blocker").is_some()
        && text("restart_at").is_some_and(|r| r.chars().any(|c| c.is_ascii_digit()));
    let deadline = text("deadline").and_then(|d| chrono::DateTime::parse_from_rfc3339(d).ok());
    terms && deadline.is_some_and(|d| d.timestamp_millis() > now_ms as i64)
}

/// Why the pause `doc` keeps `host` out of placed work at `now_ms`, else `None`.
pub fn host_paused(doc: &Value, host: &str, now_ms: u64) -> Option<String> {
    let hosts: Vec<&str> = doc.get("hosts")?.as_array()?.iter().filter_map(Value::as_str).collect();
    if hosts.is_empty() || !in_force(doc, now_ms) {
        return None;
    }
    let name = host.trim().to_ascii_lowercase();
    let name = name.split('.').next().unwrap_or_default();
    let runs = |g: &str| glob::Pattern::new(&g.to_ascii_lowercase()).is_ok_and(|p| p.matches(name));
    if name.is_empty() || hosts.iter().any(|g| runs(g)) {
        return None;
    }
    let since = doc.get("since").and_then(Value::as_str).unwrap_or("?");
    Some(format!(
        "paused: the fleet pause since {since} runs only {} (fleet-pause.json)",
        hosts.join(", ")
    ))
}

/// Why this host's pause keeps `host` out of placed work now (`load`, `host_paused`).
pub fn paused_now(host: &str) -> Option<String> {
    host_paused(&load()?, host, crate::store::now_ms())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "fleet_pause_tests.rs"]
mod tests;

//! A configurable placement hold: a document an operator points acpmux at keeps every host it
//! does not allow out of placed work, held like a registry hold, so `_acpmux/place`, `session
//! move --machine auto` (and a named target), the wake placer and the rebalancer never send a
//! chat there. Off unless configured: with `ACPMUX_PLACEMENT_HOLD_FILE` unset (or its file
//! missing or unreadable) nothing is held.
//!
//! This is the first step of one move broker: the daemon's own placement applies the same
//! admission to every route, a move to Cloud included. Before, only the lane placer read such a
//! hold, so a move through acpmux could land a chat on a held host.
//!
//! The document is a JSON object: `{"hold": true, "why": "...", "until": "<RFC 3339>", "allow":
//! ["host-glob", ...]}`. The hold is in force while `hold` is true, `why` is not empty and
//! `until` is still ahead (a hold always ends). It lists the hosts still allowed (`allow`, globs
//! on the name's first label, any case); every other host is held. A hold with no `allow` list
//! holds no host.

use serde_json::Value;
use std::path::{Path, PathBuf};

/// The environment variable that names the hold document; unset, no hold is read.
pub const FILE_ENV: &str = "ACPMUX_PLACEMENT_HOLD_FILE";

/// The hold file this daemon reads (`FILE_ENV`), `None` when none is configured.
pub fn path() -> Option<PathBuf> {
    std::env::var_os(FILE_ENV).filter(|v| !v.is_empty()).map(PathBuf::from)
}

/// The hold document at `path`, `None` when it is missing or is not a JSON object.
pub fn read(path: &Path) -> Option<Value> {
    let doc: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    doc.is_object().then_some(doc)
}

/// The hold this daemon reads now (`path`, `read`).
pub fn load() -> Option<Value> {
    read(&path()?)
}

/// Whether the hold `doc` is in force at `now_ms`: `hold` true, a reason, an end still ahead.
pub fn in_force(doc: &Value, now_ms: u64) -> bool {
    if doc.get("hold").and_then(Value::as_bool) != Some(true) {
        return false;
    }
    let text =
        |k: &str| doc.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
    let until = text("until").and_then(|d| chrono::DateTime::parse_from_rfc3339(d).ok());
    text("why").is_some() && until.is_some_and(|d| d.timestamp_millis() > now_ms as i64)
}

/// Why the hold `doc` keeps `host` out of placed work at `now_ms`, else `None`.
pub fn host_held(doc: &Value, host: &str, now_ms: u64) -> Option<String> {
    let allow: Vec<&str> = doc.get("allow")?.as_array()?.iter().filter_map(Value::as_str).collect();
    if allow.is_empty() || !in_force(doc, now_ms) {
        return None;
    }
    let name = host.trim().to_ascii_lowercase();
    let name = name.split('.').next().unwrap_or_default();
    let allowed =
        |g: &str| glob::Pattern::new(&g.to_ascii_lowercase()).is_ok_and(|p| p.matches(name));
    if name.is_empty() || allow.iter().any(|g| allowed(g)) {
        return None;
    }
    let why = doc.get("why").and_then(Value::as_str).unwrap_or_default().trim();
    Some(format!("held: {why} (placement hold allows only {})", allow.join(", ")))
}

/// Why this daemon's hold keeps `host` out of placed work now (`load`, `host_held`).
pub fn held_now(host: &str) -> Option<String> {
    host_held(&load()?, host, crate::store::now_ms())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "placement_hold_tests.rs"]
mod tests;

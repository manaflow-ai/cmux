//! Warm lane slots on a host, for the router's locality term (RFD 0220).
//!
//! Each lane host keeps a few checkouts of the main repos ready at origin's tip (`wt slots fill`,
//! cmux-infra `tools/lane_slots_fill.py`) and says so in `~/.cache/wt/lane-slots.json`
//! (`lane_slots.status_doc`: `{"v": 1, "host", "at", "repos": {REPO: {"ready", "target", ...}}}`).
//! A lane's `wt new` on a host with a ready slot took 13.5 s against 59.7 s without one (median of
//! three, a lane Mac, 2026-12-15), so the pick sends a lane for REPO to a host holding a ready slot
//! of it, after the hard fit and before the room count (`placement::place_ranked`). Leo,
//! 2026-12-15: "or guaranteed warm slots... how could you speed up making code and reading code
//! itself! and codifying it!"
//!
//! This daemon reads its own file into `_acpmux/host_health` as `laneSlots: {REPO: READY}`
//! ([`read_now`]); a peer's link keeps it with the rest of its reading (`peer_health::trim`). A
//! file that is missing, unreadable, not the contract's, or older than [`STALE_MS`] by its own
//! `at` gives no `laneSlots`: unknown, which the pick weighs as no slot. The age is judged on the
//! host that wrote the file, so no two hosts' clocks are compared.

use serde_json::{Map, Value, json};
use std::path::PathBuf;

/// Another file instead (tests, a host whose `wt` keeps its cache elsewhere).
pub const FILE_ENV: &str = "ACPMUX_LANE_SLOTS_FILE";
/// A file older than this says nothing about now: the fill pass writes it at least every 10 min
/// (`lane_slots.REFILL_S`), and the router's own plan is fresh for 15 (`ROUTER_FRESH_S`).
pub const STALE_MS: u64 = 15 * 60 * 1000;
/// The most repos a reading carries.
pub const MAX_REPOS: usize = 8;
/// The most ready slots one repo counts (more is the same as many).
const MAX_READY: u64 = 1000;
/// Read no more than this: the contract's file is a few hundred bytes.
const MAX_FILE: u64 = 64 * 1024;

/// `~/.cache/wt/lane-slots.json`, or [`FILE_ENV`] when set.
pub fn path() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os(FILE_ENV).filter(|p| !p.is_empty()) {
        return Some(PathBuf::from(p));
    }
    Some(dirs::home_dir()?.join(".cache/wt/lane-slots.json"))
}

/// This host's `laneSlots` now, or `None` when unknown (module docs). Off the runtime's workers.
pub async fn read_now() -> Option<Value> {
    use tokio::io::AsyncReadExt;
    let file = tokio::fs::File::open(path()?).await.ok()?;
    let mut bytes = Vec::new();
    file.take(MAX_FILE + 1).read_to_end(&mut bytes).await.ok()?;
    parse(&bytes, crate::store::now_ms())
}

/// The `laneSlots` a file's bytes give at `now` (Unix ms): `{REPO: READY}`, or `None` when the
/// file is too big, not version 1, has no readable `at`, is older than [`STALE_MS`] or dated
/// more than that ahead, or lists no repo.
pub fn parse(bytes: &[u8], now: u64) -> Option<Value> {
    if bytes.len() as u64 > MAX_FILE {
        return None;
    }
    let doc: Value = serde_json::from_slice(bytes).ok()?;
    if doc.get("v").and_then(Value::as_u64) != Some(1) {
        return None;
    }
    let at = doc.get("at").and_then(Value::as_str).and_then(crate::clock_text::rfc3339_ms)?;
    if now.abs_diff(at) > STALE_MS {
        return None;
    }
    let repos = doc.get("repos")?.as_object()?;
    let ready: Map<String, Value> = repos
        .iter()
        .filter_map(|(repo, r)| Some((repo.clone(), json!(r.get("ready")?.as_u64()?))))
        .collect();
    sanitize(&Value::Object(ready))
}

/// `laneSlots` as this daemon passes it on, from its own file or a peer's answer: at most
/// [`MAX_REPOS`] repos with a short lowercase name ([`repo_key`]'s shape) and a whole count.
/// Anything else is left out; `None` when nothing is left or it is not an object.
pub fn sanitize(v: &Value) -> Option<Value> {
    let named = |k: &str| {
        (1..=40).contains(&k.len())
            && k.bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"._-".contains(&b))
    };
    let out: Map<String, Value> = v
        .as_object()?
        .iter()
        .filter(|(k, _)| named(k))
        .filter_map(|(k, n)| Some((k.clone(), json!(n.as_u64()?.min(MAX_READY)))))
        .take(MAX_REPOS)
        .collect();
    (!out.is_empty()).then_some(Value::Object(out))
}

/// The key a repo has in the file, as `lane_slots.repo_key` names it: the last part of
/// `OWNER/NAME` (or a path, or a URL) without `.git`, lowercase, with the short spellings
/// `hq` and `infra` for `cmuxterm-hq` and `cmux-infra`.
pub fn repo_key(repo: &str) -> String {
    let name = repo.trim().trim_end_matches('/').rsplit(['/', ':']).next().unwrap_or_default();
    let name = name.strip_suffix(".git").unwrap_or(name).to_ascii_lowercase();
    match name.as_str() {
        "hq" => "cmuxterm-hq".into(),
        "infra" => "cmux-infra".into(),
        _ => name,
    }
}

/// Ready slots of `repo` in a host's reading: `None` when the reading has no `laneSlots`
/// (unknown), `Some(0)` when it has them and none of `repo`.
pub fn ready(health: &Value, repo: &str) -> Option<u64> {
    let slots = health.get("laneSlots")?.as_object()?;
    Some(slots.get(&repo_key(repo)).and_then(Value::as_u64).unwrap_or(0))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lane_slots_tests.rs"]
mod tests;

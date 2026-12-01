//! The workaround ledger (RFD 0220 B6): every create that bypassed placement, one JSONL row in
//! `$ACPMUX_HOME/router-ledger.jsonl`, read back by `acpmux router ledger --since 24h`.
//!
//! The daemon that starts the session writes it, once, after the session exists. A create
//! bypassed placement when no router decided it (`autoPlace`, the autocloud `placedBy`, or a
//! peer daemon's placement redirect, [`ROUTED_FIELD`]) and either:
//! - `over_cap`: it was admitted on this host at or past its `max_lanes` (a pinned
//!   `--host H` or a create here on a full host), by an agent or a script (the person's own
//!   start is the person's call, not a workaround); or
//! - `unrouted`: no placement decision attached, by an agent or a script on this host's own
//!   socket: either it came from an ssh login (`ssh HOST acpmux new`: the login chose the host,
//!   told by its process chain, `sender_program::launcher`), or its client never offered the
//!   create to placement (no `placeRedirect`: an MCP or raw-protocol `new` that took this host by
//!   default). An aside (ephemeral) is its parent's, not a placement.
//!
//! Each row says who (`createdBy`: the launching session, or `script` with its program and
//! `via: ssh`), from where (`createdBy.host`), which host started it, live/max then, and why: the
//! launcher's `--bypass-why` text ([`WHY_FIELD`]), else `unrouted` or `pinned past max_lanes`.

use crate::store::{CreatedBy, CreatorKind};
use serde_json::{Value, json};
use std::io::Write as _;
use std::path::{Path, PathBuf};

/// `_meta.acpmux` marker `admission_redirect::forwarded` sets: the placement engine chose
/// this host.
pub const ROUTED_FIELD: &str = "routed";
/// `_meta.acpmux` text a launcher gives for its bypass (`acpmux new --bypass-why`).
pub const WHY_FIELD: &str = "bypassWhy";
/// The ledger is cut to its newest half past this size.
const MAX_BYTES: u64 = 4 << 20;
/// The longest `why` kept, in chars.
const MAX_WHY: usize = 500;

/// Why a create is a workaround.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reason {
    OverCap,
    Unrouted,
}

impl Reason {
    pub fn as_str(self) -> &'static str {
        match self {
            Reason::OverCap => "over_cap",
            Reason::Unrouted => "unrouted",
        }
    }
}

fn meta(params: &Value) -> Option<&Value> {
    params.pointer("/_meta/acpmux")
}

/// A router chose where this create runs: `autoPlace`, the autocloud placer, or a daemon's
/// placement redirect.
pub fn decided(params: &Value) -> bool {
    let Some(m) = meta(params) else { return false };
    let yes = |k: &str| m.get(k).and_then(Value::as_bool) == Some(true);
    yes(super::admission::AUTO_PLACE_FIELD)
        || yes(ROUTED_FIELD)
        || m.get("placedBy").and_then(Value::as_str).is_some_and(|p| !p.is_empty())
}

/// Whether the create `by` made, admitted `over` (`(live, max)` past the cap) and asked with
/// `params`, bypassed placement; `local`: its connection is this host's own (not a peer link).
pub fn bypass(
    by: &CreatedBy,
    local: bool,
    over: Option<(usize, u64)>,
    params: &Value,
) -> Option<Reason> {
    if decided(params) {
        return None;
    }
    let ssh = by.via.as_deref() == Some(super::created_by::VIA_SSH);
    let offered = meta(params)
        .and_then(|m| m.get(super::admission_redirect::FIELD))
        .is_some_and(|v| !v.is_null() && v != &Value::Bool(false));
    let aside =
        meta(params).and_then(|m| m.get("ephemeral")).and_then(Value::as_bool) == Some(true);
    if local && by.kind != CreatorKind::Person && !aside && (ssh || !offered) {
        return Some(Reason::Unrouted);
    }
    (over.is_some() && by.kind != CreatorKind::Person).then_some(Reason::OverCap)
}

/// The ledger row for session `id`.
pub fn event(
    reason: Reason,
    by: &CreatedBy,
    id: &str,
    live: usize,
    max: Option<u64>,
    params: &Value,
) -> Value {
    let asked = meta(params)
        .and_then(|m| m.get(WHY_FIELD))
        .and_then(Value::as_str)
        .map(|w| w.trim().chars().take(MAX_WHY).collect::<String>())
        .filter(|w| !w.is_empty());
    let why = asked.unwrap_or_else(|| match reason {
        Reason::Unrouted => "unrouted".into(),
        Reason::OverCap => "pinned past max_lanes".into(),
    });
    let name = meta(params).and_then(|m| m.get("name")).and_then(Value::as_str);
    json!({
        "at": now_ms(),
        "kind": "workaround",
        "reason": reason.as_str(),
        "why": why,
        "createdBy": by,
        "host": super::start_gate::host_label(),
        "live": live,
        "max": max,
        "sessionId": id,
        "name": name,
        // Who owns the bypass in NOW: the launching session's lead (its tree's root).
        "lead": by.lead.as_deref().or(by.session.as_deref()),
    })
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64)
}

/// `$ACPMUX_HOME/router-ledger.jsonl`.
pub fn path() -> PathBuf {
    crate::config::home().join("router-ledger.jsonl")
}

/// Appends `event` to this host's ledger; logged, never failing the create.
pub fn record(event: &Value) {
    tracing::info!(target: "router_ledger", "workaround {event}");
    if let Err(e) = record_to(&path(), event) {
        tracing::warn!("router ledger not written: {e}");
    }
}

static WRITING: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Appends `event` to `path`, cut to its newest half past [`MAX_BYTES`].
pub fn record_to(path: &Path, event: &Value) -> std::io::Result<()> {
    let _held = WRITING.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    if std::fs::metadata(path).is_ok_and(|m| m.len() > MAX_BYTES) {
        let text = std::fs::read_to_string(path).unwrap_or_default();
        let lines: Vec<&str> = text.lines().collect();
        let kept = lines[lines.len() / 2..].join("\n");
        let tmp = path.with_extension("jsonl.tmp");
        std::fs::write(&tmp, format!("{kept}\n"))?;
        std::fs::rename(&tmp, path)?;
    }
    let mut f = std::fs::OpenOptions::new().create(true).append(true).open(path)?;
    writeln!(f, "{event}")
}

/// The ledger rows in `path` at or after `since_ms`, oldest first.
pub fn read(path: &Path, since_ms: u64) -> Vec<Value> {
    let text = std::fs::read_to_string(path).unwrap_or_default();
    text.lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .filter(|v| v.get("at").and_then(Value::as_u64).is_some_and(|at| at >= since_ms))
        .collect()
}

/// Who launched a row: the launching session, else `script:PROGRAM` (`/ssh` from an ssh login).
pub fn launcher_of(row: &Value) -> String {
    let by = row.get("createdBy");
    let get = |k: &str| by.and_then(|b| b.get(k)).and_then(Value::as_str);
    match (get("kind"), get("session")) {
        (Some("agent"), Some(s)) => format!("session:{s}"),
        (kind, _) => {
            let mut out = kind.unwrap_or("script").to_owned();
            if let Some(p) = get("process") {
                out.push(':');
                out.push_str(p);
            }
            if let Some(v) = get("via") {
                out.push('/');
                out.push_str(v);
            }
            out
        }
    }
}

/// `acpmux router ledger --since D [--json]`: this host's bypasses in the window, then a count
/// per launcher.
pub fn ledger_main(since: &str, json_out: bool) -> anyhow::Result<()> {
    let window = crate::cli::run::ls::parse_duration_ms(since)?;
    let rows = read(&path(), now_ms().saturating_sub(window));
    let mut per: std::collections::BTreeMap<String, usize> = Default::default();
    for row in &rows {
        *per.entry(launcher_of(row)).or_default() += 1;
    }
    if json_out {
        println!(
            "{}",
            json!({"since": since, "path": path(), "count": rows.len(), "perLauncher": per, "events": rows})
        );
        return Ok(());
    }
    if rows.is_empty() {
        println!("no placement bypasses in the last {since} ({})", path().display());
        return Ok(());
    }
    for row in &rows {
        let s = |k: &str| row.get(k).and_then(Value::as_str).unwrap_or("-").to_owned();
        let from = row.pointer("/createdBy/host").and_then(Value::as_str).unwrap_or("-");
        let max = row.get("max").and_then(Value::as_u64).map_or("-".into(), |m| m.to_string());
        let live = row.get("live").and_then(Value::as_u64).unwrap_or(0);
        println!(
            "{}  {}  {} from {}  on {} {}/{}  {}  {}",
            row.get("at").and_then(Value::as_u64).unwrap_or(0),
            s("reason"),
            launcher_of(row),
            from,
            s("host"),
            live,
            max,
            s("sessionId"),
            s("why"),
        );
    }
    println!("{} bypasses in the last {since}:", rows.len());
    for (who, n) in per {
        println!("  {n}  {who}");
    }
    Ok(())
}

#[cfg(test)]
#[path = "workaround_ledger_tests.rs"]
mod tests;

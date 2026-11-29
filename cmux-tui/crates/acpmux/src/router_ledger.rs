//! The router's workaround ledger (RFD 0220 B6): one JSON line per session create that went
//! around placement, in `router-ledger.jsonl` under the acpmux home (owner-only), so bypasses
//! per launcher are counted instead of guessed.
//!
//! A create is a bypass when nothing placed it and no person asked for it in person
//! ([`bypass`]):
//!
//! - `unrouted`: it carries no placement decision at all, as a bare `ssh HOST acpmux new` or an
//!   MCP `new` with no machine does. `acpmux new` says what it decided in
//!   `_meta.acpmux.placeChoice` ([`CHOICE_FIELD`]: `auto` for a placed start, `pinned` for
//!   `--machine HOST` or `--machine local`); a create a peer daemon forwarded was decided there.
//! - `pinned_over_cap`: a pinned create on a host at or past its `lanes.max_lanes` that started
//!   here all the same (a cap only warns, `hub/admission.rs`).
//!
//! A create the placement moved (to a peer, or into a filler's room), an Auto one, a person's
//! own, a sub-session, a fork and a composer aside are never bypasses.
//!
//! A line (`kind: "workaround"`) names who launched it (the caller session, else the connection),
//! from where (`origin`, and the forwarding peer's `createdBy` when one stamped it), this host,
//! the host's live sessions and cap at that instant, and why: the launcher's own text
//! (`_meta.acpmux.placeWhy`, `acpmux new --why` or `ACPMUX_PLACE_WHY`), else `unrouted`.
//! `acpmux router ledger --since 24h --json` reads it back with a count per launcher.
//!
//! Writing it never fails a create: an error is logged once and the create goes on. Past
//! [`CAP`] it moves to `router-ledger.jsonl.1` (replacing the one before).

use serde_json::{Value, json};
use std::io::Write;
use std::path::{Path, PathBuf};

/// The ledger's file name under the acpmux home.
pub const FILE: &str = "router-ledger.jsonl";
/// `_meta.acpmux` field naming the CLI's placement decision: `auto` or `pinned`.
pub const CHOICE_FIELD: &str = "placeChoice";
/// `_meta.acpmux` field carrying the launcher's reason for going around placement.
pub const WHY_FIELD: &str = "placeWhy";
/// The environment `acpmux new` reads `placeWhy` from when `--why` is not given.
pub const WHY_ENV: &str = "ACPMUX_PLACE_WHY";
/// `why` when the launcher gave none.
pub const UNROUTED: &str = "unrouted";
/// The longest `why` kept, in characters.
const WHY_MAX: usize = 300;

/// The size past which the next line starts a new ledger, the old one kept as [`previous`].
const CAP: u64 = 4 << 20;

/// Where the ledger is: `ACPMUX_HOME` (or the default home)'s [`FILE`].
pub fn path() -> PathBuf {
    crate::config::home().join(FILE)
}

/// The ledger's previous copy, beside it.
pub(crate) fn previous(path: &Path) -> PathBuf {
    path.with_extension("jsonl.1")
}

/// What placement decided for a create, as the daemon reads it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Route {
    /// The placement picked the host (`--machine auto`, the app's Auto start).
    Auto,
    /// The launcher named the host (`--machine HOST`, `--machine local`, or a peer forwarded it).
    Pinned,
    /// No decision came with it.
    Unrouted,
}

impl Route {
    pub fn as_str(self) -> &'static str {
        match self {
            Route::Auto => "auto",
            Route::Pinned => "pinned",
            Route::Unrouted => "unrouted",
        }
    }
}

/// The route of a create from its `_meta.acpmux` (`meta`) and whether a peer daemon forwarded it.
pub fn route_of(meta: Option<&Value>, from_peer: bool) -> Route {
    let field = |k: &str| meta.and_then(|m| m.get(k));
    if field(crate::hub::admission::AUTO_PLACE_FIELD).and_then(Value::as_bool) == Some(true) {
        return Route::Auto;
    }
    match field(CHOICE_FIELD).and_then(Value::as_str) {
        Some("auto") => Route::Auto,
        Some(_) => Route::Pinned,
        None if from_peer => Route::Pinned,
        None => Route::Unrouted,
    }
}

/// The launcher's reason from `_meta.acpmux.placeWhy`, trimmed and bounded; none when empty.
pub fn why_of(meta: Option<&Value>) -> Option<String> {
    let text = meta?.get(WHY_FIELD)?.as_str()?.trim();
    (!text.is_empty()).then(|| text.chars().take(WHY_MAX).collect())
}

/// The kind of bypass a create is, if any (module docs). `route`: None for a create the ledger
/// does not watch. `moved`: the placement moved it. `over`: the host is at or past its cap.
pub fn bypass(route: Option<Route>, person: bool, moved: bool, over: bool) -> Option<&'static str> {
    if person || moved {
        return None;
    }
    match route? {
        Route::Auto => None,
        Route::Unrouted => Some("unrouted"),
        Route::Pinned if over => Some("pinned_over_cap"),
        Route::Pinned => None,
    }
}

/// One bypass, as [`record`] writes it.
pub struct Bypass<'a> {
    pub kind: &'a str,
    pub route: Route,
    /// The launcher: the caller session (`session ID`), else the connection.
    pub who: &'a str,
    pub caller: Option<&'a str>,
    /// The connection's origin (`Local`, `Peer`, ...).
    pub origin: &'a str,
    /// Who launched it, as the daemon decided it (`hub/created_by.rs`'s `CreatedBy`: kind,
    /// session, via, launcher, host; a proven peer's stamp for a forwarded create).
    pub created_by: Option<&'a Value>,
    pub name: Option<&'a str>,
    pub live: usize,
    pub max: Option<u64>,
    pub why: Option<String>,
}

impl Bypass<'_> {
    /// The line, stamped `at` (ms since the epoch) and `host`.
    pub fn line(&self, at: u64, host: &str) -> Value {
        json!({
            "at": at,
            "kind": "workaround",
            "bypass": self.kind,
            "route": self.route.as_str(),
            "who": self.who,
            "caller": self.caller,
            "origin": self.origin,
            "createdBy": self.created_by,
            "name": self.name,
            "host": host,
            "live": self.live,
            "max": self.max,
            "why": self.why.as_deref().unwrap_or(UNROUTED),
        })
    }
}

/// Append `bypass` to this host's ledger, logged too. From the daemon's create path: written by
/// one writer thread, so a create never waits on the file.
pub fn record(bypass: &Bypass<'_>) {
    let line = bypass.line(crate::store::now_ms(), &crate::pairing::machine_name());
    tracing::info!(target: "acpmux::router_ledger", "router workaround: {line}");
    queued(line);
}

fn queued(line: Value) {
    static WRITER: std::sync::OnceLock<Option<std::sync::mpsc::Sender<Value>>> =
        std::sync::OnceLock::new();
    let writer = WRITER.get_or_init(|| {
        let (tx, rx) = std::sync::mpsc::channel::<Value>();
        std::thread::Builder::new()
            .name("acpmux-router-ledger".into())
            .spawn(move || rx.into_iter().for_each(|l| write_to(&path(), &l)))
            .ok()
            .map(|_| tx)
    });
    match writer {
        Some(tx) => {
            if let Err(std::sync::mpsc::SendError(line)) = tx.send(line) {
                write_to(&path(), &line);
            }
        }
        None => write_to(&path(), &line),
    }
}

/// Append `line` to the ledger at `path`, rotating past [`CAP`]. An error is logged once.
pub(crate) fn write_to(path: &Path, line: &Value) {
    if let Err(e) = append(path, line) {
        static SAID: std::sync::Once = std::sync::Once::new();
        SAID.call_once(|| tracing::warn!("router ledger {} not written: {e}", path.display()));
    }
}

fn append(path: &Path, line: &Value) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    if std::fs::metadata(path).is_ok_and(|m| m.len() >= CAP) {
        std::fs::rename(path, previous(path))?;
    }
    let mut options = std::fs::OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut file = options.open(path)?;
    let mut text = serde_json::to_string(line).unwrap_or_default();
    text.push('\n');
    file.write_all(text.as_bytes())
}

/// The ledger's lines at `path` (its previous copy first) at or after `since` ms, oldest first.
/// A line that does not parse (a torn write) is skipped.
pub fn read(path: &Path, since: u64) -> Vec<Value> {
    [previous(path), path.to_path_buf()]
        .iter()
        .filter_map(|p| std::fs::read_to_string(p).ok())
        .flat_map(|text| {
            text.lines().filter_map(|l| serde_json::from_str::<Value>(l).ok()).collect::<Vec<_>>()
        })
        .filter(|l| l.get("at").and_then(Value::as_u64).is_some_and(|at| at >= since))
        .collect()
}

/// The launcher a line counts for, from its `createdBy`: the agent session (`session ID`), the
/// person, or a script's program (`PROGRAM via ssh on HOST`); else its caller session, else `who`.
pub fn launcher(line: &Value) -> String {
    let field = |k: &str| line.get("createdBy").and_then(|b| b.get(k)).and_then(Value::as_str);
    let caller = line.get("caller").and_then(Value::as_str);
    if let Some(session) = field("session").or(caller) {
        return format!("session {session}");
    }
    if field("kind") == Some("person") {
        return "person".into();
    }
    if let Some(program) = field("launcher") {
        let via = field("via").map(|v| format!(" via {v}")).unwrap_or_default();
        let host = field("host").map(|h| format!(" on {h}")).unwrap_or_default();
        return format!("{program}{via}{host}");
    }
    line.get("who").and_then(Value::as_str).map(str::to_owned).unwrap_or_else(|| "unknown".into())
}

/// Bypasses per launcher, most first: `[{"launcher", "count", "bypass": {KIND: N}, "last"}]`.
pub fn by_launcher(lines: &[Value]) -> Vec<Value> {
    let mut groups: std::collections::BTreeMap<String, (u64, serde_json::Map<String, Value>, u64)> =
        Default::default();
    for line in lines {
        let entry = groups.entry(launcher(line)).or_default();
        entry.0 += 1;
        let kind = line.get("bypass").and_then(Value::as_str).unwrap_or("unknown");
        let n = entry.1.get(kind).and_then(Value::as_u64).unwrap_or(0);
        entry.1.insert(kind.to_owned(), json!(n + 1));
        entry.2 = entry.2.max(line.get("at").and_then(Value::as_u64).unwrap_or(0));
    }
    let mut rows: Vec<Value> = groups
        .into_iter()
        .map(|(launcher, (count, kinds, last))| {
            json!({"launcher": launcher, "count": count, "bypass": kinds, "last": last})
        })
        .collect();
    rows.sort_by(|a, b| b["count"].as_u64().cmp(&a["count"].as_u64()));
    rows
}

#[cfg(test)]
#[path = "router_ledger_tests.rs"]
mod tests;

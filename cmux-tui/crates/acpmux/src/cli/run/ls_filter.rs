//! Multi-status and `--cwd` folder filters for `acpmux ls` (CLI parity with MCP `ls`).

use anyhow::Result;
use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::Value;

/// Parse a comma-separated `--status` value (e.g. `"running,waiting"`) into normalized lowercase tokens.
pub(super) fn parse_status_filters(raw: Option<&str>) -> Vec<String> {
    let Some(s) = raw else { return Vec::new() };
    s.split(',')
        .map(|part| part.trim().to_ascii_lowercase())
        .filter(|part| !part.is_empty())
        .collect()
}

/// A single non-synthetic status token that can be pushed down to the daemon RPC `status` filter.
pub(super) fn daemon_status_filter(statuses: &[String]) -> Option<&str> {
    if statuses.len() == 1 {
        let one = statuses[0].as_str();
        if !matches!(one, "stuck" | "waiting") {
            return Some(one);
        }
    }
    None
}

/// True when the daemon should exclude closed rows (non-empty status list that omits `"closed"`).
pub(super) fn exclude_closed_for_statuses(statuses: &[String]) -> bool {
    !statuses.is_empty() && !statuses.iter().any(|s| s == "closed")
}

/// True when every requested status is `"closed"` (so open summaries can be skipped).
pub(super) fn only_closed_statuses(statuses: &[String]) -> bool {
    !statuses.is_empty() && statuses.iter().all(|s| s == "closed")
}

/// True when every requested status is `"waiting"` (so summaries without pending permissions can be skipped).
pub(super) fn only_waiting_statuses(statuses: &[String]) -> bool {
    !statuses.is_empty() && statuses.iter().all(|s| s == "waiting")
}

/// True when row `s` satisfies any requested status in `statuses` (empty list matches all).
pub(super) fn status_matches(row: &Value, statuses: &[String]) -> bool {
    if statuses.is_empty() {
        return true;
    }
    let pend = row.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0;
    let st = row.get("status").and_then(Value::as_str).unwrap_or("");
    let state = row.get("state").and_then(Value::as_str).unwrap_or("");
    statuses.iter().any(|want| match want.as_str() {
        "stuck" => state == "stuck",
        "waiting" => pend,
        other => st.eq_ignore_ascii_case(other),
    })
}

/// Parse repeatable / comma-separated filter values into normalized lowercase tokens.
pub(super) fn parse_csv_filters(raw: &[String]) -> Vec<String> {
    raw.iter()
        .flat_map(|item| item.split(','))
        .map(|part| part.trim().to_ascii_lowercase())
        .filter(|part| !part.is_empty())
        .collect()
}

/// True when row `s` is NOT excluded by any status in `excluded` (empty list excludes nothing).
pub(super) fn status_not_excluded(row: &Value, excluded: &[String]) -> bool {
    excluded.is_empty() || !status_matches(row, excluded)
}

/// True when row `s` matches `include` (if non-empty) and does NOT match `exclude` on `agent`/`harness`.
pub(super) fn agent_matches(row: &Value, include: &[String], exclude: &[String]) -> bool {
    if include.is_empty() && exclude.is_empty() {
        return true;
    }
    let agent = row
        .get("agent")
        .or_else(|| row.get("harness"))
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let in_ok = include.is_empty()
        || (!agent.is_empty() && include.iter().any(|want| agent.eq_ignore_ascii_case(want)));
    let ex_ok = exclude.is_empty()
        || agent.is_empty()
        || !exclude.iter().any(|drop| agent.eq_ignore_ascii_case(drop));
    in_ok && ex_ok
}

/// Case-insensitive substring match against a session row's `cwd` field.
pub(super) fn cwd_matches(row: &Value, needle: Option<&str>) -> bool {
    let Some(raw) = needle.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    let lower = raw.to_ascii_lowercase();
    row.get("cwd")
        .and_then(Value::as_str)
        .is_some_and(|cwd| cwd.to_ascii_lowercase().contains(&lower))
}

/// `acpmux ls`'s flags (`cli/command.rs` `Command::Ls`).
#[derive(clap::Args, Debug, Clone)]
pub struct LsArgs {
    /// Only sessions whose handle, ID, or name matches (a name glob: `*`, `?`; `host/glob` for one
    /// peer's), or with this session id (bare, or a peer's `host/id`).
    #[arg(value_name = "PATTERN")]
    pub(super) patterns: Vec<String>,
    /// The same as a PATTERN (repeatable): `--name 'review-*'`.
    #[arg(long = "name", value_name = "PATTERN")]
    pub(super) name_patterns: Vec<String>,
    /// Include tool inventories in JSON rows (otherwise read `session info SESSION`); a peer's
    /// rows' are read from each session's peer.
    #[arg(long)]
    pub(super) with_tools: bool,
    /// Only sessions in these states (comma-separated): running, ready, idle, closed, waiting, stuck.
    #[arg(long)]
    pub(super) status: Option<String>,
    /// Exclude sessions in these states (repeatable or comma-separated): running, ready, idle,
    /// closed, waiting, stuck.
    #[arg(long = "exclude-status", value_name = "STATUS")]
    pub(super) exclude_status: Vec<String>,
    /// Only sessions using these agents/harnesses (repeatable or comma-separated, case-insensitive).
    #[arg(long = "agent", alias = "harness", value_name = "AGENT")]
    pub(super) agents: Vec<String>,
    /// Exclude sessions using these agents/harnesses (repeatable or comma-separated,
    /// case-insensitive).
    #[arg(long = "exclude-agent", alias = "exclude-harness", value_name = "AGENT")]
    pub(super) exclude_agents: Vec<String>,
    /// Only sessions whose working directory contains this substring (case-insensitive).
    #[arg(long, alias = "folder", value_name = "SUBSTR")]
    pub(super) cwd: Option<String>,
    /// Only sessions with a pending permission request.
    #[arg(long)]
    pub(super) pending: bool,
    /// Only sessions carrying this tag (key or key=value).
    #[arg(long)]
    pub(super) tag: Option<String>,
    /// Only settled chats (archived with a reason, `hub/auto_settle.rs`): the same as
    /// `--tag settled`.
    #[arg(long, conflicts_with = "tag")]
    pub(super) settled: bool,
    /// Return at most N sessions, newest first. With `--json`, `nextCursor` names where the
    /// next ones start (`--cursor`); null when none is left.
    #[arg(long, value_name = "N", value_parser = clap::value_parser!(u64).range(1..))]
    pub(super) limit: Option<u64>,
    /// Read one page: the sessions after the `nextCursor` a paged `--json` listing printed
    /// (`--limit` of them, else 1000), and the page's own `nextCursor`. An empty one is the
    /// first page. A page may repeat the row the last one ended on, never skip one: a chat and
    /// its copy on a peer updated in the same millisecond share one cursor on older daemons, and
    /// a page of one past it holds two rows, as one row would hand that cursor back.
    #[arg(long, value_name = "CURSOR")]
    pub(super) cursor: Option<String>,
    /// Select comma-separated fields from each session record; a dotted path reads a nested
    /// one (`turn.activity`, `lane.state`, `tags.area`).
    #[arg(long, value_name = "FIELD[,FIELD…]")]
    pub(super) fields: Option<String>,
    /// Only sessions updated within this duration (for example `24h` or `30m`).
    #[arg(long, value_name = "DURATION")]
    pub(super) since: Option<String>,
    /// Only live sessions: any status but closed.
    #[arg(long)]
    pub(super) live: bool,
    /// Only closed sessions (`--status closed`); `--json` rows carry `close`: who closed each,
    /// why, and its outcome (`done`, `dropped`, `unfinished`).
    #[arg(long, conflicts_with_all = ["live", "status"])]
    pub(super) closed: bool,
    /// Only sessions on this machine: its name, or this machine's (`local` too). `--host` still
    /// works. Without it `ls` lists every machine's sessions, and says so on stderr: a script
    /// after its own sessions passes `--machine local`.
    #[arg(long = "machine", alias = "host", value_name = "MACHINE")]
    pub(super) host: Option<String>,
    /// Text view: also what the compact view hides (closed, reviewer, sub- and unnamed sessions).
    #[arg(long, short)]
    pub(super) all: bool,
    /// Text view: every column (AGENT, STATUS, STUCK, the usage columns and LAST, the last
    /// prompt); the daemon reads each chat's usage first.
    #[arg(long, short)]
    pub(super) wide: bool,
    /// Print only one exact session id per line (`sessionId`, or `peer/sessionId` for remote rows)
    /// for unambiguous scripting/piping into `acpmux last`, `acpmux info`, `acpmux search -s`,
    /// `acpmux archive`, or `acpmux unarchive`.
    #[arg(long, short = 'q', conflicts_with_all = ["fields", "wide", "leads"])]
    pub(super) quiet: bool,
    /// Print only the count of matching sessions (`<N>` in text mode, `{"count": N}` with `--json`).
    #[arg(long, conflicts_with_all = ["fields", "wide", "quiet", "leads", "summary"])]
    pub(super) count: bool,
    /// Print one-line aggregate counts of matching sessions by status, agent, host, and pending
    /// permissions (structured JSON object with `--json`).
    #[arg(long, conflicts_with_all = ["fields", "wide", "quiet", "count", "leads"])]
    pub(super) summary: bool,
    /// Sort listed sessions by `updated` (default, newest first), `name` (A-Z), `status`, or
    /// `turns` (most first).
    #[arg(
        long,
        value_name = "KEY",
        value_parser = ["updated", "name", "status", "turns"],
        conflicts_with_all = ["leads", "archived", "cursor"],
    )]
    pub(super) sort: Option<String>,
    /// Reverse the `acpmux ls` sort order (oldest first for default `updated`, Z-A for `name`, etc.).
    #[arg(long, short = 'r', conflicts_with_all = ["leads", "archived", "cursor"])]
    pub(super) reverse: bool,
    /// Only the leaders: each live session other live sessions report to (their tag
    /// `lane.reportsTo`), once, with `reports` (those sessions' names), most reports first
    /// (`ls_leads.rs`). The coordinator, its deputies and the area owners each are one.
    #[arg(long, conflicts_with_all = [
        "patterns", "name_patterns", "status", "exclude_status", "agents", "exclude_agents", "cwd", "pending", "tag", "settled", "limit", "cursor", "since", "host", "all",
    ])]
    pub(super) leads: bool,
    /// Only the archived chats (the chat menu's Archive, `acpmux archive`, or the setting
    /// `agents.chats.archiveInactive`), the newest archive first, with when each was archived and
    /// by whom; `--json` rows carry `archivedAt` and `archivedBy` (`ls_archived.rs`).
    #[arg(long, conflicts_with = "leads")]
    pub(super) archived: bool,
    /// Internal: read the send relay's listing once and keep it as the cache a listing that
    /// misses the far budget serves (`cli/ls_far.rs` starts it detached).
    #[arg(long, hide = true)]
    pub(super) refresh_relay_cache: bool,
}

/// The rows `--live` and `--host` keep.
pub(super) struct RowFilter {
    live: bool,
    host: Option<String>,
    /// This machine's name, which `--host` takes for a local row (as `local` too).
    own: String,
}

impl RowFilter {
    pub(super) fn new(live: bool, host: Option<&str>, own: String) -> Result<Self> {
        let host = host.map(str::trim).filter(|h| !h.is_empty()).map(str::to_ascii_lowercase);
        Ok(Self { live, host, own })
    }

    /// Whether either is set.
    pub(super) fn narrows(&self) -> bool {
        self.live || self.host.is_some()
    }

    /// `--host` names this machine: no peer's row is kept.
    pub(super) fn local_only(&self) -> bool {
        self.host.as_deref().is_some_and(|h| h == "local" || self.own.eq_ignore_ascii_case(h))
    }

    pub(super) fn keeps(&self, row: &Value) -> bool {
        (!self.live || is_live(row))
            && self.host.as_deref().is_none_or(|want| {
                let host = row["peer"].as_str().filter(|p| !p.is_empty());
                match host {
                    Some(peer) => peer.eq_ignore_ascii_case(want),
                    None => want == "local" || self.own.eq_ignore_ascii_case(want),
                }
            })
    }
}

/// The machines a listing can keep rows of (lowercase), when it names them: `--machine HOST`,
/// or patterns that are each `HOST/...` with no glob in HOST (a slash pattern matches only a
/// peer's row, `select::name_matches`). `None`: any machine's row may be kept.
pub(super) fn named_machines(
    patterns: &[String],
    host: Option<&str>,
) -> Option<std::collections::BTreeSet<String>> {
    let host = host.map(str::trim).filter(|h| !h.is_empty()).map(str::to_ascii_lowercase);
    let from_patterns: Option<std::collections::BTreeSet<String>> = if patterns.is_empty() {
        None
    } else {
        patterns
            .iter()
            .map(|pattern| {
                let (machine, _) = pattern.split_once('/')?;
                (!machine.is_empty() && !machine.contains(['*', '?']))
                    .then(|| machine.to_ascii_lowercase())
            })
            .collect()
    };
    match (host, from_patterns) {
        (Some(host), Some(mut machines)) => {
            machines.retain(|m| *m == host);
            Some(machines)
        }
        (Some(host), None) => Some(std::collections::BTreeSet::from([host])),
        (None, machines) => machines,
    }
}

/// Whether a row is a live session: any status but closed.
pub(super) fn is_live(row: &Value) -> bool {
    row["status"].as_str() != Some("closed")
}

/// Unambiguous session key for `acpmux ls -q/--quiet`: `sessionId` (prefixed with `peer/` for
/// remote sessions) so duplicate session names across hosts or machines never cause ambiguity in
/// downstream `acpmux last`, `acpmux info`, or `acpmux search -s` commands.
pub(super) fn quiet_session_key(row: &Value) -> String {
    let id = row
        .get("sessionId")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("");
    match row.get("peer").and_then(Value::as_str).map(str::trim).filter(|p| !p.is_empty()) {
        Some(peer) if !id.is_empty() && !id.starts_with(&format!("{peer}/")) => {
            format!("{peer}/{id}")
        }
        _ => id.to_owned(),
    }
}

/// Render `acpmux ls -q/--quiet`: one runnable session key per line.
pub(super) fn render_quiet(sessions: &[Value]) -> String {
    let mut out = String::new();
    for session in sessions {
        let key = quiet_session_key(session);
        if !key.is_empty() {
            out.push_str(&key);
            out.push('\n');
        }
    }
    out
}

/// Deterministic rank for `--sort status`: active work first, closed last.
fn status_sort_rank(row: &Value) -> u8 {
    let pend = row.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0;
    let state = row.get("state").and_then(Value::as_str).unwrap_or("");
    let st = row.get("status").and_then(Value::as_str).unwrap_or("");
    if state == "stuck" {
        2
    } else if pend {
        1
    } else if st.eq_ignore_ascii_case("running") {
        0
    } else if st.eq_ignore_ascii_case("ready") {
        3
    } else if st.eq_ignore_ascii_case("idle") {
        4
    } else if st.eq_ignore_ascii_case("closed") {
        5
    } else {
        6
    }
}

/// Primary label for `--sort name` (case-insensitive non-empty `name`, fallback `handle`, then `sessionId`).
fn name_sort_key(row: &Value) -> String {
    ["name", "handle", "sessionId"]
        .into_iter()
        .find_map(|field| {
            row.get(field).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
        })
        .unwrap_or("")
        .to_ascii_lowercase()
}

/// Primary turn count for `--sort turns`.
fn turns_sort_key(row: &Value) -> u64 {
    row.get("turns").or_else(|| row.get("turnCount")).and_then(Value::as_u64).unwrap_or(0)
}

/// Sort `acpmux ls` rows deterministically by `updated` (newest first), `name` (A-Z), `status`,
/// or `turns` (most first), optionally reversed.
pub(super) fn sort_sessions(sessions: &mut [Value], sort_by: Option<&str>, reverse: bool) {
    let key = sort_by.unwrap_or("updated");
    sessions.sort_by_erased(|a, b| {
        let a_updated = a.get("updatedAt").and_then(Value::as_u64).unwrap_or(0);
        let b_updated = b.get("updatedAt").and_then(Value::as_u64).unwrap_or(0);
        let a_id = a.get("sessionId").and_then(Value::as_str).unwrap_or("");
        let b_id = b.get("sessionId").and_then(Value::as_str).unwrap_or("");
        let ord = match key {
            "name" => name_sort_key(a)
                .cmp(&name_sort_key(b))
                .then_with(|| b_updated.cmp(&a_updated))
                .then_with(|| a_id.cmp(b_id)),
            "status" => status_sort_rank(a)
                .cmp(&status_sort_rank(b))
                .then_with(|| b_updated.cmp(&a_updated))
                .then_with(|| a_id.cmp(b_id)),
            "turns" => turns_sort_key(b)
                .cmp(&turns_sort_key(a))
                .then_with(|| b_updated.cmp(&a_updated))
                .then_with(|| a_id.cmp(b_id)),
            _ => b_updated.cmp(&a_updated).then_with(|| a_id.cmp(b_id)),
        };
        if reverse { ord.reverse() } else { ord }
    });
}

/// Build aggregate counts for `acpmux ls --summary` (sorted keys via `BTreeMap`).
pub(super) fn summarize_sessions(sessions: &[Value]) -> Value {
    let mut by_status: std::collections::BTreeMap<String, usize> =
        std::collections::BTreeMap::new();
    let mut by_agent: std::collections::BTreeMap<String, usize> = std::collections::BTreeMap::new();
    let mut by_host: std::collections::BTreeMap<String, usize> = std::collections::BTreeMap::new();
    let mut pending_sessions: usize = 0;

    for row in sessions {
        let status = row
            .get("status")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("unknown")
            .to_ascii_lowercase();
        *by_status.entry(status).or_default() += 1;

        let agent = row
            .get("agent")
            .or_else(|| row.get("harness"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("unknown")
            .to_ascii_lowercase();
        *by_agent.entry(agent).or_default() += 1;

        let host = row
            .get("peer")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("local")
            .to_owned();
        *by_host.entry(host).or_default() += 1;

        if row.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0 {
            pending_sessions += 1;
        }
    }

    serde_json::json!({
        "total": sessions.len(),
        "byStatus": by_status,
        "byAgent": by_agent,
        "byHost": by_host,
        "pendingPermissions": pending_sessions,
    })
}

/// Format the JSON object from [`summarize_sessions`] as a single scannable line.
pub(super) fn render_summary(doc: &Value) -> String {
    let total = doc.get("total").and_then(Value::as_u64).unwrap_or(0);
    let mut sections = vec![format!("total={total}")];

    let fmt_map = |key: &str| -> Option<String> {
        let map = doc.get(key)?.as_object()?;
        if map.is_empty() {
            return None;
        }
        let mut pairs: Vec<(&String, u64)> =
            map.iter().filter_map(|(k, v)| v.as_u64().filter(|&n| n > 0).map(|n| (k, n))).collect();
        if pairs.is_empty() {
            return None;
        }
        pairs.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        Some(pairs.into_iter().map(|(k, n)| format!("{k}={n}")).collect::<Vec<_>>().join(" "))
    };

    if let Some(s) = fmt_map("byStatus") {
        sections.push(format!("status: {s}"));
    }
    if let Some(s) = fmt_map("byAgent") {
        sections.push(format!("agent: {s}"));
    }
    if let Some(s) = fmt_map("byHost") {
        sections.push(format!("host: {s}"));
    }
    let pend = doc.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0);
    if pend > 0 {
        sections.push(format!("pending={pend}"));
    }
    format!("{}\n", sections.join(" | "))
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "ls_filter_tests.rs"]
mod tests;

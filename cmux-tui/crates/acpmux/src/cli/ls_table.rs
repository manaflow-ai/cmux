//! The text `acpmux ls` prints (`--json` is the daemon's list as it is).
//!
//! By default the list is compact (Leo, 2026-10-30: "acpmux ls should probably not be overly...
//! verbose? i guess"): only the live lanes someone named, one short line each, NAME, HOST (only
//! while some row is on a peer), STATE, TURNS, AGE, WARN (only while some row breaks a usage
//! rule) and STUCK, the short reason a lane needs someone. Closed sessions, reviewer boxes,
//! sub-sessions and sessions with only their harness's generated name are hidden and counted on
//! a last line. `--all` lists those too; `--wide` prints every column (AGENT, STATUS, the usage
//! columns and LAST).
//! STATE is one of four (`hub/session_state.rs`): working, waiting, done, errored, never
//! unknown (Leo, 2026-11-27: "if things are unreachable, they're waiting or they're working or
//! they're done or they're errored and may or may not need to be continued"). A peer whose link
//! is down never drops out: its rows read from their last-known facts, waiting on the host for
//! 15 minutes, then errored when unfinished, and a `DOWN` line per such peer says so. A down peer
//! that fleet-registry.json means to be down (retired, idle-stopped or on demand,
//! [`registry_pauses`]) has its rows waiting on that, and its line reads `PAUSED`.

use super::output::short;
use cmux_json::JsonGet as _;
use serde_json::Value;
use std::collections::BTreeMap;

/// Why fleet-registry.json means each machine to be down, by its name and aliases (lowercased):
/// `retired` (`retired: true`, or a status that starts "retired"), `idle-stopped` (a status that
/// starts so: powered off by its idle guard, started again when work asks) or `on demand`
/// (`on_demand: true`). The marks leo-workspace tools/host_state.py reads. No registry, none.
pub fn registry_pauses() -> BTreeMap<String, String> {
    crate::placement::load_registry().map(|reg| pauses_of(&reg)).unwrap_or_default()
}

fn pauses_of(reg: &Value) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    let Some(machines) = reg.get("machines").and_then(Value::as_object) else { return out };
    for (name, m) in machines {
        let status = m.get("status").and_then(Value::as_str).unwrap_or("").trim().to_lowercase();
        let why = if m.get("retired") == Some(&Value::Bool(true)) || status.starts_with("retired") {
            "retired"
        } else if status.starts_with("idle-stopped") {
            "idle-stopped"
        } else if m.get("on_demand") == Some(&Value::Bool(true)) {
            "on demand"
        } else {
            continue;
        };
        let aliases = m.get("aliases").and_then(Value::as_array).into_iter().flatten();
        for n in std::iter::once(name.as_str()).chain(aliases.filter_map(Value::as_str)) {
            out.insert(n.to_lowercase(), why.to_owned());
        }
    }
    out
}

/// Why the registry means PEER to be down, if it does.
fn paused<'a>(pauses: &'a BTreeMap<String, String>, peer: &str) -> Option<&'a str> {
    pauses.get(&peer.to_lowercase()).map(String::as_str)
}

/// `acpmux ls --help` examples.
pub const HELP: &str = "Examples:
  acpmux ls                       live named lanes: handle · name, host, harness, state, turns, age
  acpmux ls --all                 also closed, reviewer, sub- and unnamed sessions
  acpmux ls --wide                every column (AGENT, STATUS, usage, LAST)
  acpmux ls --status stuck        only stuck sessions (a filter hides nothing else)
  acpmux ls --leads               the leaders: each live session others report to, with its reports
  acpmux ls --archived            archived chats, newest archive first: when, and by whom (auto)
  acpmux ls --live --machine cosmic-gray   that machine's live sessions (--machine local: this one)
  acpmux --json ls --fields name,state,peer   for scripts: the daemon's rows, unchanged
  acpmux ls 'review-27*' --fields name,turn.activity   name globs (host/glob: one peer's); dotted fields

ls lists every machine's sessions, and says so on stderr when its rows span machines; a script
after this machine's own sessions passes --machine local.
STUCK is why a lane needs someone: permission, capacity, harness down, failed turn, stalled 12m,
harness sandbox (its harness refuses every command).
STATE is one of four: working, waiting, done or errored (needs a decision: continue elsewhere or
drop). A peer that cannot be reached waits 15 minutes, then its unfinished sessions read errored;
its sessions are last known. ls never starts a daemon.
Usage (--wide): LAUNCHER, CAP (autocompact cap, or none), CTX (context now), CMP (compactions),
SUBS (subagents live/started), TOK24H and $24H; ? is a value acpmux could not read, never 0.";

/// Which rows and columns the text list shows.
#[derive(Clone, Copy, Debug, Default)]
pub struct View {
    /// Rows the compact list hides, listed too.
    pub all: bool,
    /// Every column, not the compact few.
    pub wide: bool,
}

/// Why the compact list hides a row; `None` for one it lists.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Hidden {
    Closed,
    /// Archived (`acpmux archive`, the inactive archive, the lifecycle pass): off the lists,
    /// counted, as the app's list leaves them out; `ls --archived` lists them.
    Archived,
    Reviewer,
    SubSession,
    Unnamed,
}

const HIDDEN_ORDER: [(Hidden, &str); 5] = [
    (Hidden::Closed, "closed"),
    (Hidden::Archived, "archived"),
    (Hidden::Reviewer, "reviewers"),
    (Hidden::SubSession, "sub-sessions"),
    (Hidden::Unnamed, "unnamed"),
];

fn hidden(row: &Value) -> Option<Hidden> {
    if row.get_str("status").unwrap_or("") == "closed" {
        return Some(Hidden::Closed);
    }
    if crate::cli::run::ls_archived::archived(row) {
        return Some(Hidden::Archived);
    }
    let tags = row
        .get("tags")
        .and_then(Value::as_object)
        .into_iter()
        .flat_map(|tags| tags.keys().map(String::as_str));
    if crate::review_box::is(row.get_str("harness").unwrap_or(""), tags) {
        return Some(Hidden::Reviewer);
    }
    if row.get("parentId").is_some_and(|p| !p.is_null()) {
        return Some(Hidden::SubSession);
    }
    if !named(row) {
        return Some(Hidden::Unnamed);
    }
    None
}

/// Whether someone named the session: not empty, and not the `HARNESS` or `HARNESS-N` name the
/// daemon gives a session started without one (`hub/new_request.rs` `unique_name_among`).
fn named(row: &Value) -> bool {
    let name = row.get_str("name").unwrap_or("");
    if name.trim().is_empty() {
        return false;
    }
    // The daemon says so (`nameGiven`); a session from before it was kept says so by its title
    // source, renamed (`named`) or started under a name and not yet prompted (`launched`).
    if row["nameGiven"] == true
        || matches!(row.get_str("titleSource").unwrap_or(""), "named" | "launched")
    {
        return true;
    }
    let harness = row.get_str("harness").unwrap_or("");
    let generated = name.strip_prefix(harness).is_some_and(|rest| {
        rest.is_empty()
            || rest
                .strip_prefix('-')
                .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
    });
    harness.is_empty() || !generated
}

/// The peer a row lives on; `None` for this machine's.
fn host(row: &Value) -> Option<&str> {
    row.get("peer").and_then(Value::as_str).filter(|p| !p.is_empty())
}

/// Whether the row is a peer's last-known copy, its peer unreachable now.
fn unreadable(row: &Value) -> bool {
    row["stale"] == true
        || host(row).is_some()
            && row
                .get("peerState")
                .and_then(Value::as_str)
                .is_some_and(|s| s != "connected" && s != "degraded")
}

/// One of four, never unknown (`hub/session_state.rs`; Leo: "they're waiting or they're working
/// or they're done or they're errored"). A row from a host that does not answer resolves from
/// its last-known facts here, at print time, so the 15-minute grace is read now.
fn state(row: &Value, now: u64, pauses: &BTreeMap<String, String>) -> String {
    let down = host(row).and_then(|h| paused(pauses, h));
    crate::hub::session_state::of_row(row, now, down).state.as_str().to_owned()
}

fn pending(row: &Value) -> u64 {
    row.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0)
}

/// The short reason a lane needs someone, or empty: a permission it waits on, a pause acpmux
/// ends by itself ("paused: capacity, resumes 04:30Z"), the daemon's stuck reason (capacity, the
/// harness down), a stalled, failed or lost turn, a question, or a harness
/// whose sandbox refuses every command.
fn stuck(row: &Value, now: u64, pauses: &BTreeMap<String, String>) -> String {
    if unreadable(row) {
        // Never the link's own word (reconnecting, offline): what the row waits on, or why it
        // errored. A host the fleet registry pauses names itself and why ("<host> idle-stopped"),
        // as one that is not answering does ("<host> answering").
        let pauses_for = host(row).and_then(|h| paused(pauses, h));
        return crate::hub::session_state::of_row(row, now, pauses_for).on;
    }
    match pending(row) {
        0 => {}
        1 => return "permission".into(),
        n => return format!("{n} permissions"),
    }
    // Parked on the rate limit: nothing starts until `acpmux retry` or the person's own prompt
    // (`hub/rate_hold.rs`).
    if row.get("rateLimitParked").and_then(Value::as_u64).is_some() {
        return "rate-limited, parked: acpmux retry".into();
    }
    // Paused (acpmux continues it by itself: a waiting retry, the account's rate-limit hold) or
    // stranded (its last turn failed and nothing will): `hub/pause_state.rs`.
    let pause = crate::hub::pause_state::of_row(row);
    if let Some(state @ crate::hub::pause_state::PauseState::Paused { .. }) = &pause {
        return crate::hub::pause_state::row_line(row, state);
    }
    match row.get_str("stuckReason").unwrap_or("") {
        "" => {}
        "capacity" => return "capacity".into(),
        "harness_unavailable" => return "harness down".into(),
        other => return other.replace('_', " "),
    }
    // A registered desktop chat the daemon cannot reach (`hub/bridge.rs` `UNREACHABLE_TAG`):
    // its state, before the command that ends it (`--json` and `session info` show it whole).
    let unreachable = row.pointer("/tags/bridge.unreachable").and_then(Value::as_str);
    if let Some(state) = unreachable.and_then(|t| t.split(':').next()).filter(|s| !s.is_empty()) {
        return state.to_owned();
    }
    let lane = &row["lane"];
    if let Some(since) = lane["stalledSince"].as_u64() {
        return format!("stalled {}", ago(now, since));
    }
    if let Some(state) = &pause {
        return crate::hub::pause_state::row_line(row, state);
    }
    match lane["state"].as_str() {
        Some("failed") => "failed turn".into(),
        Some("lost") => "lost turn".into(),
        Some("input") => "question".into(),
        // Every command it runs is refused now: its harness's own sandbox did not start
        // (`harnessSandboxFailing`). A past refusal it recovered from says nothing here.
        _ if harness_sandbox_failing(row) => "harness sandbox".into(),
        _ => String::new(),
    }
}

/// Whether the row's harness refuses commands now: `harnessSandboxFailing`, or, from an older
/// daemon or a peer that sends only `harnessSandboxFailed`, that timestamp (it then meant the
/// failure lasted). An explicit false is a recovery.
fn harness_sandbox_failing(row: &Value) -> bool {
    match row.get("harnessSandboxFailing").and_then(Value::as_bool) {
        Some(failing) => failing,
        None => row.get("harnessSandboxFailed").and_then(Value::as_u64).is_some(),
    }
}

/// The WARN cell: `warn` when the row breaks a usage rule (`usageWarnings`, `hub/usage_warnings.rs`),
/// one word so the default listing stays compact (Leo 2026-10-30: "acpmux ls should probably not
/// be overly... verbose?"); wide names each rule with its number and the command that answers it
/// (`ctx 412k: acpmux send lane-1 /compact | sessions rotate lane-1`). A respawn that waits
/// for the turn to end (`respawnPending`, `hub/profile_respawn.rs`) comes first, in full in both:
/// `respawn pending: profile changed`. A live agent host on another build than the daemon's
/// (`hostBuildDiffers`, `hub/views/host_build.rs`) is `other build`; wide names the host's build.
fn warn(row: &Value, wide: bool) -> String {
    let respawn = row
        .get("respawnPending")
        .and_then(Value::as_str)
        .map(|why| format!("respawn pending: {why}"));
    let other_build =
        (row.get("hostBuildDiffers").and_then(Value::as_bool) == Some(true)).then(|| {
            match row.get("hostBuild").and_then(Value::as_str).filter(|_| wide) {
                Some(host) => format!("other build: {host}"),
                None => "other build".to_owned(),
            }
        });
    let usage = row.get("usageWarnings").and_then(Value::as_array).filter(|w| !w.is_empty()).map(
        |warnings| {
            if !wide {
                return "warn".to_owned();
            }
            warnings
                .iter()
                .map(crate::hub::usage_warnings::with_command)
                .collect::<Vec<_>>()
                .join("; ")
        },
    );
    respawn.into_iter().chain(other_build).chain(usage).collect::<Vec<_>>().join("; ")
}

/// The wide view's usage columns, read from `usageStats` (`hub/usage_view.rs`).
const USAGE_HEADER: [&str; 7] = ["LAUNCHER", "CAP", "CTX", "CMP", "SUBS", "TOK24H", "$24H"];

/// A row's usage cells: its launcher, autocompact cap (its tokens; `capped` when a cap is set
/// but its value could not be read; `none` when nothing caps it), the last
/// call's context, compactions, subagents live/started, and the last day's tokens and cost. A
/// value acpmux could not read is `?`, never 0; a row without `usageStats` (a harness it does not
/// read, records not found yet) is all `?`.
fn usage(row: &Value) -> [String; 7] {
    let stats = &row["usageStats"];
    let tokens = |n: u64| match n {
        n if n >= 999_500 => format!("{:.1}M", n as f64 / 1e6),
        n if n >= 1_000 => format!("{}k", n.saturating_add(500) / 1000),
        n => n.to_string(),
    };
    let unknown = || "?".to_owned();
    let count = |k: &str| stats[k].as_u64().map_or_else(unknown, |n| n.to_string());
    let cap = match (stats["autocompact"].as_str(), stats["autocompactCap"].as_u64()) {
        (Some("capped"), Some(n)) => tokens(n),
        (Some("capped"), None) => "capped".to_owned(),
        (Some("none"), _) => "none".to_owned(),
        _ => unknown(),
    };
    let cost = match stats["costUsd24h"].as_f64() {
        Some(c) if c >= 10.0 => format!("${c:.0}"),
        Some(c) => format!("${c:.2}"),
        None => unknown(),
    };
    [
        short(stats["launcher"].as_str().unwrap_or("?"), 10),
        cap,
        stats["contextTokens"].as_u64().map_or_else(unknown, tokens),
        count("compactions24h"),
        format!("{}/{}", count("subagentsLive"), count("subagents24h")),
        stats["tokens24h"].as_u64().map_or_else(unknown, tokens),
        cost,
    ]
}

/// How long ago `at` was, from `now` (both in ms): `12s`, `4m`, `3h`, `2d`.
pub(crate) fn ago(now: u64, at: u64) -> String {
    let s = now.saturating_sub(at) / 1000;
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m", s / 60),
        3600..86_400 => format!("{}h", s / 3600),
        _ => format!("{}d", s / 86_400),
    }
}

/// One table: each column's cells padded to its widest, the last column unpadded.
fn table(rows: Vec<Vec<String>>) -> String {
    let columns = rows.first().map_or(0, Vec::len);
    let widths: Vec<usize> = (0..columns)
        .map(|c| {
            rows.iter().filter_map(|r| r.get(c)).map(|cell| cell.chars().count()).max().unwrap_or(0)
        })
        .collect();
    let mut out = String::new();
    for row in rows {
        let mut line = String::new();
        for (c, cell) in row.iter().enumerate() {
            if c + 1 == columns {
                line.push_str(cell);
            } else {
                line.push_str(&format!("{cell:<w$}  ", w = widths.get(c).copied().unwrap_or(0)));
            }
        }
        out.push_str(line.trim_end());
        out.push('\n');
    }
    out
}

/// The text list of `sessions` (the daemon's rows, newest first). `peers` is the daemon's peer
/// list (`_acpmux/status` `peers`), `None` when it could not be read. `filtered`: the caller
/// selected rows itself (`--status`, `--tag`, ...), so none is hidden.
pub fn render(
    sessions: &[Value],
    peers: Option<&[Value]>,
    view: View,
    filtered: bool,
    now: u64,
) -> String {
    render_paused(sessions, peers, view, filtered, now, &BTreeMap::new())
}

/// [`render`], with the peers fleet-registry.json means to be down ([`registry_pauses`]) read as
/// paused, not unknown.
pub fn render_paused(
    sessions: &[Value],
    peers: Option<&[Value]>,
    view: View,
    filtered: bool,
    now: u64,
    pauses: &BTreeMap<String, String>,
) -> String {
    render_counted(sessions, 0, peers, view, filtered, now, pauses)
}

/// [`render_paused`] of the live rows `sessions` read with `closed` closed rows beside them
/// that were counted, not read (`_acpmux/status` `closedListed`, agent service v2 row 7b): the
/// compact view hides and counts them as it does the closed rows it is sent.
pub fn render_counted(
    sessions: &[Value],
    closed: usize,
    peers: Option<&[Value]>,
    view: View,
    filtered: bool,
    now: u64,
    pauses: &BTreeMap<String, String>,
) -> String {
    let mut hidden_counts = [0usize; HIDDEN_ORDER.len()];
    // `Hidden::Closed` is first.
    if !view.all
        && !filtered
        && let Some(count) = hidden_counts.first_mut()
    {
        *count = closed;
    }
    // The daemon's order (newest first) in every view: `--limit`, `--since` and `--tag` read it.
    let shown: Vec<&Value> = sessions
        .iter()
        .filter(|row| match hidden(row) {
            Some(why) if !view.all && !filtered => {
                let i = HIDDEN_ORDER.iter().position(|(h, _)| *h == why).unwrap_or(0);
                if let Some(count) = hidden_counts.get_mut(i) {
                    *count += 1;
                }
                false
            }
            _ => true,
        })
        .collect();
    let mut out = String::new();
    if shown.is_empty() {
        out.push_str(if filtered {
            "no sessions match these filters\n"
        } else if sessions.is_empty() && closed == 0 {
            "no sessions (create one: acpmux new -m codex -n my-task)\n"
        } else {
            "no live named sessions\n"
        });
    } else {
        let with_handles = shown.iter().any(|r| r.get_str("sessionId").is_some());
        let with_host = with_handles || shown.iter().any(|r| host(r).is_some());
        let with_harness = with_handles || view.wide;
        let own = with_handles.then(crate::pairing::machine_name);
        let with_warn = shown.iter().any(|r| !warn(r, false).is_empty());
        let with_stuck = shown.iter().any(|r| !stuck(r, now, pauses).is_empty());
        let mut header = vec!["NAME"];
        if with_host {
            header.push("HOST");
        }
        if with_harness {
            header.push("AGENT");
        }
        header.push(if view.wide { "STATUS" } else { "STATE" });
        header.extend(["TURNS", "AGE"]);
        if with_stuck || view.wide {
            header.push("STUCK");
        }
        if with_warn {
            header.push("WARN");
        }
        if view.wide {
            header.extend(USAGE_HEADER);
            header.push("LAST");
        }
        let mut rows = vec![header.into_iter().map(str::to_owned).collect::<Vec<_>>()];
        for row in &shown {
            let name = row.get_str("name").unwrap_or("");
            let handle = row
                .get_str("sessionId")
                .map(|id| crate::session_handle::display(row.get_str("handle"), id));
            let bare = host(row)
                .and_then(|peer| name.strip_prefix(peer))
                .and_then(|rest| rest.strip_prefix('/'))
                .unwrap_or(name);
            let width = if view.wide { 24 } else { 32 };
            let mut cells = vec![match (alias(row), handle) {
                // The alias already says the task ("Ruby dot startup-speedups"): it is the whole name.
                (Some(alias), _)
                    if alias.to_ascii_lowercase().contains(&bare.to_ascii_lowercase()) =>
                {
                    short(&alias, width + 12)
                }
                (Some(alias), _) => format!("{} · {}", short(&alias, 24), short(bare, width)),
                (None, Some(handle)) => format!("{handle} · {}", short(bare, width)),
                (None, None) => short(name, width),
            }];
            // Who answers for it (`reply_to.rs`): a short-lived session's stable one.
            if let Some(answerer) = crate::reply_to::of_row(row) {
                if let Some(first) = cells.first_mut() {
                    *first = format!("{first} → {}", short(answerer, 24));
                }
            }
            if with_host {
                cells.push(host(row).or(own.as_deref()).unwrap_or("-").to_owned());
            }
            if with_harness {
                cells.push(short(row.get_str("harness").unwrap_or(""), 8));
            }
            cells.push(state(row, now, pauses));
            cells.push(row.get("turnCount").and_then(Value::as_u64).unwrap_or(0).to_string());
            cells.push(ago(now, row.get("updatedAt").and_then(Value::as_u64).unwrap_or(0)));
            if with_stuck || view.wide {
                cells.push(stuck(row, now, pauses));
            }
            if with_warn {
                cells.push(warn(row, view.wide));
            }
            if view.wide {
                cells.extend(usage(row));
                cells.push(short(row.get_str("lastPrompt").unwrap_or(""), 50));
            }
            rows.push(cells);
        }
        out.push_str(&table(rows));
    }
    for peer in peers.unwrap_or_default() {
        let state = peer.get_str("state").unwrap_or("");
        if state.is_empty() || state == "connected" || state == "degraded" {
            continue;
        }
        let since = peer["downSince"]
            .as_u64()
            .map(|at| format!(" for {}", ago(now, at)))
            .unwrap_or_default();
        let name = peer.get_str("name").unwrap_or("");
        out.push_str(&match paused(pauses, name) {
            Some(why) => format!(
                "PAUSED {name}: {why} in the fleet registry{since}; its sessions are last known and wait on it\n"
            ),
            None => format!(
                "DOWN {name}: not answering{since}; its sessions are last known: waiting 15m, then unfinished ones errored\n"
            ),
        });
    }
    if peers.is_none() {
        out.push_str("PEERS UNREAD: their link states could not be read; their sessions read from their last listing\n");
    }
    let hidden_total: usize = hidden_counts.iter().sum();
    if hidden_total > 0 {
        let parts: Vec<String> = HIDDEN_ORDER
            .iter()
            .zip(hidden_counts)
            .filter(|(_, n)| *n > 0)
            .map(|((_, label), n)| format!("{n} {label}"))
            .collect();
        out.push_str(&format!(
            "{hidden_total} more hidden ({}): {} ls --all\n",
            parts.join(", "),
            crate::cli::entry::program()
        ));
    }
    out
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "ls_table_tests.rs"]
mod tests;

/// A session's `session.alias` tag as people say it, which every acpmux key also routes by
/// (`hub/key_route.rs`). A tag the lane-gh broker wrote in its word alphabet carries its spaces
/// as `+` ("Logan+dot+chats-going-blank"); it reads with spaces again.
pub(crate) fn alias(row: &Value) -> Option<String> {
    let raw = row.get("tags")?.get("session.alias")?.as_str()?;
    let text = crate::session_handle::spoken_alias(raw);
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    (!text.is_empty()).then_some(text)
}

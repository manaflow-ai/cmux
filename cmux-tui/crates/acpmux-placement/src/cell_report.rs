//! `acpmux machine cells`: the fleet's lane hosts as one cell, read-only (RFD 0181 B2).
//!
//! Leo, 2026-11-25: "treating a bundle of computers as one defacto big scaling up and down
//! \"computer\" aka... cmux v2". Borg runs a cell from one view of what runs where against each
//! machine's quota. Ours had none. On 2026-11-25, 12 lane hosts ran past their
//! `lanes.max_lanes`, the worst with 25 live sessions on a cap of 6. And 42 live sessions ran on
//! hosts fleet-registry.json called idle-stopped, which placement refuses. No single read said so.
//!
//! [`report`] joins the registry's lane hosts (`placement::lane_hosts_at`: names, aliases, holds)
//! with the fleet session listing (`acpmux ls --json` rows). It returns, per host:
//! - the live sessions (running or waiting, or ready and active within the last hour);
//! - the cap (`lanes.max_lanes`);
//! - how far past the cap it is;
//! - why the registry keeps work off it (a hold, a reservation or a stopped `status`);
//! - whether the registry and the host disagree: the registry keeps work off it, yet sessions run there.
//!
//! It is pure, so the CLI and the tests judge the same rows. It changes nothing: placement
//! (`placement.rs`) and rebalance (`rebalance.rs`) act; this module only counts.

use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::{Map, Value, json};

/// The report's shape version.
pub const SCHEMA: &str = "acpmux-cells/v1";

/// The statuses of a session inside a turn: it holds its lane whatever else it says.
const MID_TURN: [&str; 2] = ["running", "waiting"];

/// How long a `ready` session (between turns, harness resident) keeps its slot after its last
/// activity (its last turn's end, its input start, or its creation). A session quiet longer than
/// this is idle: it holds no slot in a machine's live count, so a machine full of finished or
/// parked sessions still takes new work.
const RECENT_MS: u64 = 3_600_000;

/// Listing fields that mean a `ready` session still has work in flight.
const IN_FLIGHT: [&str; 6] = [
    "queued",
    "bgTasksRunning",
    "subagentsRunning",
    "commandsRunning",
    "children",
    "pendingPermissions",
];

/// The host a listing row runs on, canonical: its `qualifiedSessionId`'s prefix before `/`,
/// else its `peer`. This machine's own rows carry the prefix `local` (and no `peer`), so they
/// count for `own`, the name `acpmux ls --host` takes for them too: counted as `local` they
/// matched no registry machine, and the host the report runs on read 0 live (hetzner-2,
/// 2026-11-29: `cells` said 0 of 24 with 36 live sessions there, so placement packed it blind).
/// A peer row the relay lists with no qualified id (`via: relay`) counts for its `peer`.
fn row_host(row: &Value, own: &str) -> Option<String> {
    let qualified = row
        .get("qualifiedSessionId")
        .and_then(Value::as_str)
        .and_then(|q| q.split_once('/'))
        .map(|(host, _)| host)
        .filter(|h| !h.is_empty());
    let peer = row.get("peer").and_then(Value::as_str).filter(|p| !p.is_empty());
    let host = match qualified.or(peer)? {
        "local" => own,
        h => h,
    };
    (!host.is_empty()).then(|| crate::placement::canonical(host))
}

/// Epoch ms of a row's last activity: its last turn's end, its current input's start, else its
/// creation. Never `updatedAt`: the listing refreshes it on every heartbeat.
fn last_active_ms(row: &Value) -> Option<u64> {
    [row.pointer("/lastTurn/endedAt"), row.get("inputSince"), row.get("createdAt")]
        .into_iter()
        .flatten()
        .filter_map(Value::as_u64)
        .max()
}

/// Whether a listing row holds a lane at `now_ms`: mid-turn (running, waiting), or ready with a
/// live lane and either work in flight or activity within `RECENT_MS`. A ready row with no
/// timestamp at all counts (unknown keeps its lane). Idle, closed and the rest hold none.
fn row_live(row: &Value, now_ms: u64) -> bool {
    let status = row.get("status").and_then(Value::as_str).unwrap_or("");
    if MID_TURN.contains(&status) {
        return true;
    }
    if status != "ready" || row.pointer("/lane/state").and_then(Value::as_str) == Some("failed") {
        return false;
    }
    if IN_FLIGHT.iter().any(|k| row.get(*k).and_then(Value::as_u64).is_some_and(|n| n > 0)) {
        return true;
    }
    last_active_ms(row).is_none_or(|at| now_ms.saturating_sub(at) < RECENT_MS)
}

/// Why the registry keeps new work off the machine named `names[0]`: a stopped `status`, read as
/// that status, else its hold or reservation (carried in `lanes._held` by `lane_hosts_at`).
/// `held_at` folds a stopped `status` into `_held` too, so the status is read first, or every
/// stopped host would read "held: idle-stopped ...".
fn kept_off(registry: &Value, names: &[String], lanes: &Value) -> Option<String> {
    let machine = names.first().and_then(|n| crate::placement::machine(Some(registry), n));
    if let Some(why) = machine.and_then(crate::placement::stopped) {
        return Some(why);
    }
    lanes.get("_held").and_then(Value::as_str).map(|why| format!("held: {why}"))
}

/// The cell report for `sessions` (fleet listing rows) against `registry` at `now_ms`, read
/// on the machine named `own`.
///
/// Only lane hosts are listed: registry machines with a `lanes` object. A row whose host is
/// not a lane host is counted in `liveElsewhere`. With no registry there are no lane hosts,
/// and every live row counts there.
pub fn report(registry: Option<&Value>, sessions: &[Value], now_ms: u64, own: &str) -> Value {
    let mut live_by_host: Map<String, Value> = Map::new();
    for row in sessions.iter().filter(|r| row_live(r, now_ms)) {
        if let Some(h) = row_host(row, own) {
            let n = live_by_host.get(&h).and_then(Value::as_u64).unwrap_or(0);
            live_by_host.insert(h, json!(n.saturating_add(1)));
        }
    }
    let total_live: u64 = live_by_host.values().filter_map(Value::as_u64).sum();
    let lane_hosts: Vec<(Vec<String>, Value)> = crate::placement::lane_hosts_at(registry, now_ms)
        .unwrap_or_default()
        .into_iter()
        .filter(|(_, lanes)| lanes.is_object())
        .collect();

    let mut hosts = Vec::new();
    let (mut over_hosts, mut live_over, mut on_kept_off, mut disagree, mut counted) =
        (0u64, 0u64, 0u64, 0u64, 0u64);
    for (names, lanes) in &lane_hosts {
        let live: u64 =
            names.iter().filter_map(|n| live_by_host.get(n).and_then(Value::as_u64)).sum();
        counted = counted.saturating_add(live);
        let cap = lanes.get("max_lanes").and_then(Value::as_u64);
        let over = cap.map(|c| live.saturating_sub(c)).filter(|o| *o > 0);
        let why = registry.and_then(|r| kept_off(r, names, lanes));
        let disagrees = why.is_some() && live > 0;
        if let Some(o) = over {
            over_hosts = over_hosts.saturating_add(1);
            live_over = live_over.saturating_add(o);
        }
        if disagrees {
            disagree = disagree.saturating_add(1);
            on_kept_off = on_kept_off.saturating_add(live);
        }
        hosts.push(json!({
            "host": names.first().map(String::as_str).unwrap_or_default(),
            "live": live,
            "cap": cap,
            "over": over,
            "registry": why,
            "disagrees": disagrees,
        }));
    }
    // Worst first: furthest past the cap, then most live.
    hosts.sort_by_key_erased(|h| {
        let over = h["over"].as_u64().unwrap_or(0);
        let live = h["live"].as_u64().unwrap_or(0);
        (std::cmp::Reverse(over), std::cmp::Reverse(live), h["host"].as_str().map(str::to_owned))
    });
    json!({
        "schema": SCHEMA,
        "atMs": now_ms,
        "hosts": hosts,
        "totals": {
            "laneHosts": lane_hosts.len(),
            "live": total_live,
            "overCapHosts": over_hosts,
            "liveOverCap": live_over,
            "disagreeingHosts": disagree,
            "liveOnStopped": on_kept_off,
            "liveElsewhere": total_live.saturating_sub(counted),
        },
    })
}

/// The text view: one line per host past its cap or disagreeing with the registry, then the totals.
pub fn lines(report: &Value) -> Vec<String> {
    let mut out = Vec::new();
    for h in report["hosts"].as_array().into_iter().flatten() {
        let over = h["over"].as_u64();
        let disagrees = h["disagrees"].as_bool() == Some(true);
        if over.is_none() && !disagrees {
            continue;
        }
        let host = h["host"].as_str().unwrap_or("?");
        let live = h["live"].as_u64().unwrap_or(0);
        let cap = h["cap"].as_u64().map_or("no cap".to_owned(), |c| format!("cap {c}"));
        let mut line = format!("{host}: {live} live, {cap}");
        if let Some(o) = over {
            line.push_str(&format!(", {o} over"));
        }
        if disagrees {
            let why = h["registry"].as_str().unwrap_or("kept off");
            line.push_str(&format!(
                "; the registry keeps work off it ({why}) yet sessions run there"
            ));
        }
        out.push(line);
    }
    let t = &report["totals"];
    let n = |k: &str| t[k].as_u64().unwrap_or(0);
    out.push(format!(
        "{} lane hosts, {} live sessions: {} hosts past their cap by {} sessions; {} hosts the \
         registry keeps work off run {} sessions; {} live on machines that are not lane hosts",
        n("laneHosts"),
        n("live"),
        n("overCapHosts"),
        n("liveOverCap"),
        n("disagreeingHosts"),
        n("liveOnStopped"),
        n("liveElsewhere"),
    ));
    out
}

#[cfg(test)]
#[path = "cell_report_tests.rs"]
mod tests;

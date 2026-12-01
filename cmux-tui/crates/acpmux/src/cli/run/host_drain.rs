//! `acpmux machine drain HOST`: the plan to empty a machine (`crate::host_drain` decides; this
//! reads the daemon and prints). For each chat on HOST it says what a move carries, starts
//! again, waits for or would lose, and where the chat goes: `--to auto` (each to a host
//! `_acpmux/place` gives room) or `--to PEER`.
//!
//! This build plans only: `--dry-run` is required, and nothing is held, moved or stopped. The
//! run (a placement hold, the moves, a sweep for arrivals, the final report) follows on the same
//! plan, so what a dry run prints is what a run will do.
//!
//! HOST is this machine or a peer of this daemon. A peer's chats are read as `session
//! rebalance --machine` reads them (its list, then `session info` for each), and each chat's
//! holder is asked what a move would interrupt (`_acpmux/transfer_interrupts`); a holder too old
//! to answer leaves its tasks' commands unread, which the plan says.

use super::rebalance::{acpmux_json, read_here};
use super::*;
use crate::host_drain as hd;
use crate::rebalance as rb;
use std::collections::BTreeMap;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// What one call does (`PeerCmd::Drain`'s fields).
struct Args {
    host: String,
    to: String,
    dry_run: bool,
    deadline: Option<String>,
    restart_tasks: bool,
    allow_loss: bool,
    wait: Option<String>,
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// `--to`: `auto`, or a machine that is not the one being emptied.
pub(crate) fn to_of(to: &str, host: &str) -> Result<hd::To> {
    let to = to.trim();
    if to.is_empty() || to.eq_ignore_ascii_case("auto") {
        return Ok(hd::To::Auto);
    }
    if crate::placement::canonical(to) == crate::placement::canonical(host) {
        return Err(anyhow!("--to {to} is the machine being emptied"));
    }
    Ok(hd::To::Peer(to.to_owned()))
}

/// Whether a chat's holder is worth asking what a move would interrupt: something runs for it.
fn asks(row: &Value) -> bool {
    row.get(rb::BG_TASKS).and_then(Value::as_u64).unwrap_or(0) > 0
        || row.get("workingBelow") == Some(&Value::Bool(true))
        || row.get("commandsRunning").and_then(Value::as_u64).unwrap_or(0) > 0
        || row.get("subagentsRunning").and_then(Value::as_u64).unwrap_or(0) > 0
}

/// A holder's answer to `_acpmux/transfer_interrupts`, kept when it names that schema
/// (`hub/move_interrupts.rs`).
fn interrupts_of(answer: Value) -> Option<Value> {
    let schema = answer.get("schema").and_then(Value::as_str)?;
    schema.starts_with("acpmux.move-interrupts.").then_some(answer)
}

/// Every open chat of the peer `host`, read from this hub: its list, then each chat's `session
/// info` (the host's own word; the list's can lag), as `rebalance::peer_row`s.
async fn read_peer_all(host: &str, bound: Duration) -> Result<Vec<Value>> {
    let list = acpmux_json(&["--json", "ls", "--machine", host], bound)
        .await
        .map_err(|e| anyhow!("{host}: its session list: {e}"))?;
    let rows = match list {
        Value::Array(a) => a,
        v => v.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default(),
    };
    let mut out = Vec::new();
    for r in rows.iter().filter(|r| r.get("peer").and_then(Value::as_str) == Some(host)) {
        let stripped = rb::peer_row(r);
        let Some(id) = r.get("sessionId").and_then(Value::as_str) else { continue };
        if !hd::in_scope(&stripped) {
            out.push(stripped);
            continue;
        }
        let key = format!("{host}/{id}");
        let info = acpmux_json(&["--json", "session", "info", &key], bound).await;
        out.push(info.map_or(stripped, |v| rb::peer_row(&v)));
    }
    Ok(out)
}

pub(crate) async fn run(cmd: PeerCmd, json_out: bool) -> Result<()> {
    let PeerCmd::Drain { name, to, dry_run, deadline, restart_tasks, allow_loss, wait } = cmd
    else {
        return Err(anyhow!("not a machine drain"));
    };
    let args = Args { host: name, to, dry_run, deadline, restart_tasks, allow_loss, wait };
    if !args.dry_run {
        return Err(anyhow!(
            "machine drain plans only in this build: pass --dry-run to see what a drain of {} \
             would carry, wait for and leave",
            args.host
        ));
    }
    let here = crate::host_pressure::host_name();
    let local = crate::placement::canonical(&args.host) == crate::placement::canonical(&here);
    let to = to_of(&args.to, &args.host)?;
    let mut opts = hd::Opts {
        live: args.deadline.is_some(),
        restart_tasks: args.restart_tasks,
        allow_loss: args.allow_loss,
        ..hd::Opts::default()
    };
    if let Some(d) = &args.deadline {
        ls::parse_duration_ms(d)
            .map_err(|_| anyhow!("--deadline {d:?} is not a duration such as 30m or 2h"))?;
    }
    if let Some(w) = &args.wait {
        opts.wait_ms = ls::parse_duration_ms(w)
            .map_err(|_| anyhow!("--wait {w:?} is not a duration such as 10m or 1h"))?;
    }
    let registry = crate::placement::load_registry();
    // A plan starts no daemon: with none running there is nothing to read.
    let client = connect(false).await?;
    let bound = Duration::from_secs(60);
    let rows =
        if local { read_here(&client).await?.0 } else { read_peer_all(&args.host, bound).await? };
    let mut interrupts = BTreeMap::new();
    for row in rows.iter().filter(|r| hd::in_scope(r) && asks(r)) {
        let Some(id) = row.get("sessionId").and_then(Value::as_str) else { continue };
        let key = if local { id.to_owned() } else { format!("{}/{id}", args.host) };
        // Unanswered (an older holder, a peer the question does not reach): its commands stay
        // unread and the plan says so; a drain never starts again a command it did not read.
        let asked = client.request("_acpmux/transfer_interrupts", json!({"sessionId": key})).await;
        if let Some(answer) = asked.ok().and_then(interrupts_of) {
            interrupts.insert(id.to_owned(), answer);
        }
    }
    let peers = client.request("_acpmux/peers", json!({})).await.unwrap_or(Value::Null);
    let mut targets = Vec::new();
    let mut place_error = None;
    if to == hd::To::Auto {
        let ask = json!({"work": "agent", "offInteractive": true, "outdatedOk": true});
        match client.request("_acpmux/place", ask).await {
            Ok(v) => {
                targets = rb::targets(&v, registry.as_ref(), &args.host);
                // Read from a hub for a peer, this machine is `local` in the verdict and a
                // destination like any other; emptied itself, it is not.
                if local {
                    let here = crate::placement::canonical(&here);
                    targets.retain(|t| crate::placement::canonical(&t.name) != here);
                }
            }
            Err(e) => place_error = Some(format!("{e:#}")),
        }
        rb::rearm_targets(&mut targets, &peers);
    }
    let peer_rearms = match &to {
        hd::To::Peer(p) => rb::rearms(&peers, p),
        hd::To::Auto => false,
    };
    let plan = hd::plan(hd::Input {
        host: &args.host,
        rows: &rows,
        interrupts: &interrupts,
        to,
        targets,
        peer_rearms,
        opts,
        carries: hd::CARRIES,
        now_ms: now_ms(),
    });
    if json_out {
        let mut out = plan.to_json();
        if let Some(o) = out.as_object_mut() {
            o.insert("dryRun".into(), json!(true));
            o.insert("placeError".into(), json!(place_error));
        }
        print_json(&out);
        return Ok(());
    }
    for line in plan.lines(false) {
        println!("{line}");
    }
    if let Some(e) = place_error {
        println!("  no destinations were read: {e}");
    }
    println!("  dry run: nothing was held, moved or stopped");
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_drain_tests.rs"]
mod tests;

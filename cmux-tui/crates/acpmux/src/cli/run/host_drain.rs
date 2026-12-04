//! `acpmux machine drain HOST` and `acpmux machine undrain HOST`: empty a machine of its chats
//! without losing anything (`crate::host_drain` decides; this reads the daemon, moves, and
//! writes receipts).
//!
//! A drain, in order:
//!
//! 1. holds the machine (`host_drain_hold.rs`): this daemon's placement gives it no new work;
//! 2. plans (`host_drain::plan`) and moves every chat that can leave, a few at once, each through
//!    `acpmux session move --carry-changes` (the one move path, with its own checks; a move that
//!    fails gives the chat back as it was). Between turns by default (`--after-turn`: a running
//!    turn is waited for); with `--deadline`, live (a running turn stops between two tool calls
//!    and goes on where the chat lands). A chat's waits are started again where it landed
//!    (`_acpmux/bg/rearm`);
//! 3. plans again: what waited (a task near its end, a person's answer) may move now, and a
//!    chat that arrived meanwhile moves too. It goes on until the machine is empty, or nothing
//!    left can move within the wait bound; with `--sweep` it then keeps watching for arrivals
//!    until the hold ends;
//! 4. reports: the chats moved and how long each could not take a prompt, what was carried,
//!    every chat that stays with what holds it, and what is still only on the machine.
//!
//! Run again, it resumes: the hold keeps its start and deadline, chats already moved are no
//! longer the machine's, and only what is left is planned. `--dry-run` prints the plan and
//! changes nothing.
//!
//! Receipts: `$ACPMUX_HOME/host-drain.jsonl`, one line a move and one a report.
//!
//! HOST is this machine (its name, or `local`) or a peer of this daemon. A peer's chats are read as `session
//! rebalance --machine` reads them (its list, then `session info` for each) and moved with
//! `session move HOST/ID`; each chat's holder is asked what a move would interrupt
//! (`_acpmux/transfer_interrupts`). A holder too old to answer leaves its tasks' commands
//! unread, which the plan says.

use super::rebalance::{acpmux_json, hand_off, read_here, session_move};
use super::*;
use crate::host_drain as hd;
use crate::host_drain_hold as hold;
use crate::rebalance as rb;
use std::collections::BTreeMap;
use std::io::Write as _;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The receipts file in acpmux's home.
const LOG: &str = "host-drain.jsonl";
/// Moves under way at once.
const PARALLEL: usize = 4;
/// Between two passes while something is waited for.
const PASS_GAP: Duration = Duration::from_secs(15);
/// Between two passes of a sweep over an empty machine.
const SWEEP_GAP: Duration = Duration::from_secs(60);
/// A chat whose move failed this often stays, named, for this run.
const TRIES: u32 = 2;

/// What one call does (`PeerCmd::Drain`'s fields).
struct Args {
    host: String,
    to: String,
    dry_run: bool,
    deadline: Option<String>,
    restart_tasks: bool,
    allow_loss: bool,
    wait: Option<String>,
    sweep: bool,
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

fn log_path() -> std::path::PathBuf {
    home().join(LOG)
}

fn append(line: &Value) {
    let path = log_path();
    let wrote = crate::home_fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .and_then(|mut f| writeln!(f, "{line}"));
    if let Err(e) = wrote {
        eprintln!("acpmux: could not write {}: {e}", path.display());
    }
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

/// What every pass of one drain shares.
struct Drain {
    host: String,
    local: bool,
    to: hd::To,
    opts: hd::Opts,
    registry: Option<Value>,
    client: Arc<Client>,
}

impl Drain {
    fn key(&self, id: &str) -> String {
        if self.local { id.to_owned() } else { format!("{}/{id}", self.host) }
    }

    /// The plan now, and why no destination was read (`--to auto` with no placement answer).
    async fn plan(&self) -> Result<(hd::Plan, Option<String>)> {
        let bound = Duration::from_secs(60);
        let rows = if self.local {
            read_here(&self.client).await?.0
        } else {
            read_peer_all(&self.host, bound).await?
        };
        let mut interrupts = BTreeMap::new();
        for row in rows.iter().filter(|r| hd::in_scope(r) && asks(r)) {
            let Some(id) = row.get("sessionId").and_then(Value::as_str) else { continue };
            // Unanswered (an older holder, a peer the question does not reach): its commands
            // stay unread and the plan says so; a drain never starts again a command it did
            // not read.
            let ask = json!({"sessionId": self.key(id)});
            let asked = self.client.request("_acpmux/transfer_interrupts", ask).await;
            if let Some(answer) = asked.ok().and_then(interrupts_of) {
                interrupts.insert(id.to_owned(), answer);
            }
        }
        let peers = self.client.request("_acpmux/peers", json!({})).await.unwrap_or(Value::Null);
        let mut targets = Vec::new();
        let mut place_error = None;
        if self.to == hd::To::Auto {
            let ask = json!({"work": "agent", "offInteractive": true, "outdatedOk": true});
            match self.client.request("_acpmux/place", ask).await {
                Ok(v) => {
                    targets = rb::targets(&v, self.registry.as_ref(), &self.host);
                    // Read from a hub for a peer, this machine is a destination like any
                    // other; emptied itself, it is not.
                    if self.local {
                        let here = crate::placement::canonical(&self.host);
                        targets.retain(|t| crate::placement::canonical(&t.name) != here);
                    }
                }
                Err(e) => place_error = Some(format!("{e:#}")),
            }
            rb::rearm_targets(&mut targets, &peers);
        }
        let peer_rearms = match &self.to {
            hd::To::Peer(p) => rb::rearms(&peers, p),
            hd::To::Auto => false,
        };
        let plan = hd::plan(hd::Input {
            host: &self.host,
            rows: &rows,
            interrupts: &interrupts,
            to: self.to.clone(),
            targets,
            peer_rearms,
            opts: self.opts,
            carries: hd::CARRIES,
            now_ms: now_ms(),
        });
        Ok((plan, place_error))
    }
}

/// Moves one chat as its plan says, and answers its receipt. `timeout`: the longest the move
/// waits for a turn to end (between turns) or to reach a tool boundary (live), in seconds.
async fn move_one(
    client: Arc<Client>,
    host: String,
    key: String,
    s: hd::SessionPlan,
    live: bool,
    timeout: u64,
) -> Value {
    let t0 = Instant::now();
    let secs = timeout.to_string();
    let mut flags =
        vec![key.as_str(), "--machine", &s.target, "--carry-changes", "--timeout", &secs];
    if !live {
        flags.push("--after-turn");
    }
    let answer = session_move(&flags, Duration::from_secs(timeout + 300)).await;
    let ms = t0.elapsed().as_millis() as u64;
    let row = answer.as_ref().ok().and_then(|v| v.pointer("/moves/0")).cloned();
    let moved = answer.and_then(|v| rb::moved_to(&v));
    let rearm = match &moved {
        Ok((there_host, there)) if !s.waits.is_empty() => {
            Some(hand_off(&client, &format!("{there_host}/{there}"), &key, &s.waits).await)
        }
        _ => None,
    };
    hd::receipt(&hd::Done {
        host,
        at_ms: now_ms(),
        plan: s,
        there: moved.as_ref().ok().cloned(),
        error: moved.err(),
        unavailable_ms: ms,
        rearm,
        files: row.as_ref().and_then(|r| r.pointer("/interrupts/files")).cloned(),
        carried_changes: row.as_ref().and_then(|r| r.get("carried")).cloned(),
    })
}

/// This drain's receipts so far (a resumed drain reads its earlier runs' too).
fn receipts(host: &str, since_ms: u64) -> Vec<Value> {
    receipts_in(&std::fs::read_to_string(log_path()).unwrap_or_default(), host, since_ms)
}

/// The move receipts for `host` at or after `since_ms` among the log's lines.
fn receipts_in(log: &str, host: &str, since_ms: u64) -> Vec<Value> {
    let want = crate::placement::canonical(host);
    log.lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .filter(|v| v.get("kind").and_then(Value::as_str) == Some("move"))
        .filter(|v| {
            v.get("host").and_then(Value::as_str).map(crate::placement::canonical).as_ref()
                == Some(&want)
        })
        .filter(|v| v.get("atMs").and_then(Value::as_u64).is_some_and(|at| at >= since_ms))
        .collect()
}

/// The registry's roles of `host`: work a machine does beside its chats, which no move takes.
fn roles(registry: Option<&Value>, host: &str) -> Vec<String> {
    let want = crate::placement::canonical(host);
    registry
        .and_then(|r| r.get("machines"))
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .filter(|(name, m)| {
            crate::placement::canonical(name) == want
                || m.get("aliases")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .any(|a| a.as_str().is_some_and(|a| crate::placement::canonical(a) == want))
        })
        .flat_map(|(_, m)| m.get("roles").and_then(Value::as_array).cloned().unwrap_or_default())
        .filter_map(|r| r.as_str().map(str::to_owned))
        .collect()
}

pub(crate) async fn run(cmd: PeerCmd, json_out: bool) -> Result<()> {
    let args = match cmd {
        PeerCmd::Undrain { name } if name == "local" => {
            return undrain(&crate::host_pressure::host_name(), json_out);
        }
        PeerCmd::Undrain { name } => return undrain(&name, json_out),
        PeerCmd::Drain { name, to, dry_run, deadline, restart_tasks, allow_loss, wait, sweep } => {
            Args { host: name, to, dry_run, deadline, restart_tasks, allow_loss, wait, sweep }
        }
        _ => return Err(anyhow!("not a machine drain")),
    };
    let here = crate::host_pressure::host_name();
    let mut args = args;
    // `local`: this machine, as `session move --machine local` names it.
    if args.host == "local" {
        args.host = here.clone();
    }
    let local = crate::placement::canonical(&args.host) == crate::placement::canonical(&here);
    let to = to_of(&args.to, &args.host)?;
    let mut opts = hd::Opts {
        live: args.deadline.is_some(),
        restart_tasks: args.restart_tasks,
        allow_loss: args.allow_loss,
        ..hd::Opts::default()
    };
    let deadline = match &args.deadline {
        Some(d) => Some(
            ls::parse_duration_ms(d)
                .map_err(|_| anyhow!("--deadline {d:?} is not a duration such as 30m or 2h"))?,
        ),
        None => None,
    };
    if let Some(w) = &args.wait {
        opts.wait_ms = ls::parse_duration_ms(w)
            .map_err(|_| anyhow!("--wait {w:?} is not a duration such as 10m or 1h"))?;
    }
    // A plan starts no daemon: with none running there is nothing to read.
    let client = connect(false).await?;
    let drain = Drain {
        host: args.host.clone(),
        local,
        to,
        opts,
        registry: crate::placement::load_registry(),
        client,
    };
    if args.dry_run {
        let (plan, place_error) = drain.plan().await?;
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
        return Ok(());
    }
    // The hold first: nothing new is placed here while its chats leave.
    let started = now_ms();
    let want = hold::Hold {
        host: args.host.clone(),
        since_ms: started,
        to: args.to.clone(),
        deadline_ms: deadline.map(|d| started + d),
    };
    let held = hold::set(&hold::path(), want)?;
    if !json_out {
        let resumed = if held.since_ms < started { " (resumed)" } else { "" };
        println!("{}: held{resumed}; no new work is placed here by this daemon", args.host);
    }
    let mut failures: BTreeMap<String, (u32, String)> = BTreeMap::new();
    let mut last;
    let mut released = false;
    loop {
        if hold::of(&hold::read(&hold::path()), std::slice::from_ref(&args.host)).is_none() {
            released = true;
            last = None;
            break;
        }
        let (plan, place_error) = drain.plan().await?;
        let now = now_ms();
        let wait_left = (held.since_ms + opts.wait_ms).saturating_sub(now);
        let past_deadline = held.deadline_ms.is_some_and(|d| now >= d);
        let pass = hd::pass(&plan, |id| failures.get(id).is_some_and(|(n, _)| *n >= TRIES));
        if !json_out {
            println!("{}: {}", args.host, plan.why);
        }
        if let Some(e) = &place_error {
            eprintln!("acpmux: no destinations were read: {e}");
        }
        // The longest a move waits for a turn: what is left of the wait bound (a live move:
        // of the deadline), never under a minute.
        let turn_wait = match held.deadline_ms {
            Some(d) => d.saturating_sub(now),
            None => wait_left,
        };
        let timeout = (turn_wait / 1000).clamp(60, 3600);
        let gate = Arc::new(tokio::sync::Semaphore::new(PARALLEL));
        let mut set = tokio::task::JoinSet::new();
        for s in pass.movers.iter().map(|s| (*s).clone()) {
            let (client, host, key, gate) =
                (drain.client.clone(), args.host.clone(), drain.key(&s.session_id), gate.clone());
            let live = opts.live;
            set.spawn(async move {
                let _slot = gate.acquire_owned().await;
                move_one(client, host, key, s, live, timeout).await
            });
        }
        let mut moved = 0usize;
        while let Some(done) = set.join_next().await {
            let Ok(r) = done else { continue };
            append(&r);
            let id = r.get("sessionId").and_then(Value::as_str).unwrap_or_default().to_owned();
            let name = r.get("name").and_then(Value::as_str).unwrap_or_default();
            match r.get("error").and_then(Value::as_str) {
                None => {
                    moved += 1;
                    failures.remove(&id);
                    if !json_out {
                        println!(
                            "  moved {name} to {} in {}",
                            r.get("target").and_then(Value::as_str).unwrap_or(""),
                            hd::span(r.get("unavailableMs").and_then(Value::as_u64).unwrap_or(0))
                        );
                    }
                }
                Some(e) => {
                    let n = failures.get(&id).map_or(0, |(n, _)| *n) + 1;
                    failures.insert(id, (n, e.to_owned()));
                    if !json_out {
                        println!("  {name} did not move (it is here as it was): {e}");
                    }
                }
            }
            if let Some(e) = r.pointer("/rearm/error").and_then(Value::as_str)
                && !json_out
            {
                println!("    waits: {e}");
            }
        }
        let empty = plan.sessions.is_empty();
        let waiting_now = !pass.waiting.is_empty();
        last = Some(plan);
        if empty && !args.sweep {
            break;
        }
        // Nothing moved, and nothing waited for can still end in time: this run is done.
        let waiting = waiting_now && wait_left > 0 && !past_deadline;
        if !empty && moved == 0 && !waiting && !args.sweep {
            break;
        }
        tokio::time::sleep(if empty { SWEEP_GAP } else { PASS_GAP }).await;
    }
    // What is there now, for the report: the last pass's moves are no longer the machine's.
    let left = match (released, drain.plan().await) {
        (false, Ok((plan, _))) => Some(plan),
        _ => last,
    };
    let done = receipts(&args.host, held.since_ms);
    let fails: BTreeMap<String, String> =
        failures.into_iter().map(|(id, (_, e))| (id, e)).collect();
    let report = hd::report(&hd::Outcome {
        host: &args.host,
        since_ms: held.since_ms,
        at_ms: now_ms(),
        receipts: &done,
        left: left.as_ref(),
        failures: &fails,
        roles: roles(drain.registry.as_ref(), &args.host),
        released,
    });
    append(&report);
    if json_out {
        print_json(&report);
    } else {
        for line in hd::report_lines(&report) {
            println!("{line}");
        }
    }
    let stays = report.get("stays").and_then(Value::as_array).map_or(0, Vec::len);
    if stays > 0 && !released {
        return Err(anyhow!(
            "{} is not empty: {stays} chat{} still there (run it again to resume; the hold stands)",
            args.host,
            if stays == 1 { " is" } else { "s are" }
        ));
    }
    Ok(())
}

/// `machine undrain HOST`: ends the hold. Nothing moves back by itself.
fn undrain(host: &str, json_out: bool) -> Result<()> {
    let was = hold::clear(&hold::path(), host)?;
    let moved = was
        .as_ref()
        .map_or(0, |h| receipts(&h.host, h.since_ms).iter().filter(|r| r["ok"] == true).count());
    if json_out {
        print_json(&json!({"host": host, "released": was.is_some(), "moved": moved,
            "sinceMs": was.as_ref().map(|h| h.since_ms)}));
        return Ok(());
    }
    match was {
        Some(_) => println!(
            "{host}: released; work is placed here again. The {moved} chat{} the drain moved \
             stay{} where they are (acpmux session move brings one back)",
            if moved == 1 { "" } else { "s" },
            if moved == 1 { "s" } else { "" }
        ),
        None => println!("{host}: no drain holds it"),
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_drain_tests.rs"]
mod tests;

//! `acpmux session move SESSION... --host PEER|auto [--after-turn|--interrupt] [--leave-dirty]
//! [--dry-run]` (or `--all-idle`): moves chats, history, queue, draft and folder to an ssh peer.
//!
//! Per chat, stopping at the first failing step:
//!
//! 1. Refused if moving, moved, or folder gone (`session_move_plan.rs` `refusal`). A running
//!    turn moves, stopped after in-flight tools (`transfer.rs` `begin_move_live`);
//!    `--after-turn` waits, `--interrupt` stops now; dry runs name it (`running_turn`).
//! 2. Target: named, or `auto` (`_acpmux/place`): never here, interactive
//!    (`placement::interactive`) or held (`placement::held`). `auto` asks hosts best first over
//!    fresh ssh (`walk`), skipping silent ones, ones under `placement::disk_floor` (unless all
//!    are: most free, warned), and ones lacking the agent's harness profile (`transfer.harness`
//!    would refuse late); a named one is refused before freezing. Skips print why. One checkout,
//!    one host. Hub-only machines go via `session_move_hub.rs`.
//! 3. Freeze (`transfer_begin`); later failures undo it (`transfer_abort`). Pre-copy stages
//!    history unfrozen first (`transfer::precopy`, `hub/transfer_precopy.rs`).
//! 4. Folder (`plan_folder`, replanned frozen): a checkout's branch is pushed to `origin`
//!    (unforced) as a target worktree (`wt new`, else a clone under `~/Projects/checkouts`);
//!    other home folders keep their path; `--cwd` overrides; `--carry-changes` applies
//!    uncommitted work (`session_move_carry.rs`). No owner/name `origin`: a `git bundle` over
//!    ssh makes a remote-less repo at the same path (`BUNDLE_SCRIPT`, `UNBUNDLE_SCRIPT`).
//! 5. The rest is `session transfer` (`transfer.rs`, `hub/transfer_out.rs`) over an `ssh -L`
//!    forward (`ssh_forward.rs`): paged, imported, committed. The watch knows the target, so a
//!    lost client still ends it. Commit records `movedTo {host, sessionId, cwd, branch, commit}`;
//!    a moved chat never runs here (`hub/lifecycle.rs`); `resolve` and agent links follow
//!    (`hub/locate.rs`).

use super::move_end::{MoveEnd, Reach};
use super::*;
use crate::cli::session_move_carry::{self as carry, Carry};
use crate::cli::session_move_plan::{self as plan, Checkout, Folder};
use crate::placement::move_targets::ranked;
use crate::ssh_forward::Forward;
#[cfg(test)]
use crate::ssh_forward::forward_argv;
use anyhow::{Context as _, bail};
use cmux_json::JsonSet as _;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Command as StdCommand;

#[path = "session_move_hub.rs"]
mod hub;
pub(crate) use hub::move_out;
#[path = "session_move_link.rs"]
mod link;

#[path = "session_move_interrupts.rs"]
mod interrupts;
#[path = "session_move_preflight.rs"]
mod preflight;
use link::SLOW_COPY;
#[path = "session_move_files.rs"]
mod files;
#[path = "session_move_lane.rs"]
mod lane;
#[cfg(test)]
use lane::prefixed_branch;
pub(crate) use lane::{branch_prefix, lane_of, push_or_prefixed, push_refusal};
#[path = "session_move_secret_offer.rs"]
mod secret_offer;
#[path = "session_move_snapshot.rs"]
pub(crate) mod snapshot;
#[path = "session_move_steps.rs"]
mod steps;
use steps::move_steps;
#[path = "session_move_target_ask.rs"]
mod target_ask;

/// Default `--timeout` for `--after-turn`.
pub(crate) const DEFAULT_TURN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(600);

/// How often a move that waits on something says what (`waiting`).
const PROGRESS_EVERY: std::time::Duration = std::time::Duration::from_secs(5);

/// `fut`, logging chat and step to stderr every [`PROGRESS_EVERY`]: a `--cwd --after-turn`
/// move once sat 12 minutes silent.
async fn waiting<T>(chat: &str, step: &str, fut: impl std::future::Future<Output = T>) -> T {
    progress_every(PROGRESS_EVERY, fut, |secs| eprintln!("{}", progress_line(chat, step, secs)))
        .await
}

/// `move: CHAT: STEP (Ns so far)`.
fn progress_line(chat: &str, step: &str, secs: u64) -> String {
    format!("move: {chat}: {step} ({secs}s so far)")
}

/// Runs `fut`; `tick(secs)` every `every`.
async fn progress_every<T>(
    every: std::time::Duration,
    fut: impl std::future::Future<Output = T>,
    mut tick: impl FnMut(u64),
) -> T {
    tokio::pin!(fut);
    let start = tokio::time::Instant::now();
    let mut ticks = tokio::time::interval_at(start + every, every);
    loop {
        tokio::select! {
            out = &mut fut => return out,
            _ = ticks.tick() => tick(start.elapsed().as_secs()),
        }
    }
}

/// Grace past `--timeout` for the daemon's bound (old daemons wait 15 min).
const TURN_TIMEOUT_SLACK: std::time::Duration = std::time::Duration::from_secs(10);

/// [`super::transfer::begin_move`], logging `--after-turn` waits; times out at
/// `turn_timeout`.
async fn begin_waiting(
    src: &mut MoveEnd<'_>,
    id: &str,
    name: &str,
    watch: Option<Value>,
    args: &MoveArgs,
    staged: Option<&super::transfer::Staged>,
) -> Result<super::transfer::Begun> {
    // Neither flag: a running turn moves with the chat, between its tool calls.
    if !args.interrupt && !args.after_turn {
        let live =
            super::transfer::begin_move_live(src, id, watch, super::transfer::TOOL_WAIT, staged);
        return waiting(name, "freezing the chat for its move", live).await;
    }
    let running = (args.interrupt, args.after_turn);
    let bound = args.after_turn.then_some(args.turn_timeout);
    let begin = super::transfer::begin_staged(src, id, watch, running, staged, bound);
    let Some(bound) = bound else {
        return waiting(name, "freezing the chat for its move", begin).await;
    };
    let step = format!("waiting for its running turn to end (at most {}s)", bound.as_secs());
    match tokio::time::timeout(bound + TURN_TIMEOUT_SLACK, waiting(name, &step, begin)).await {
        Ok(Ok(begun)) => Ok(begun),
        // Bound hit in `hub/transfer_out.rs`.
        Ok(Err(e)) if format!("{e:#}").contains("did not end within") => {
            Err(e.context(after_turn_failed(name, bound)))
        }
        Ok(Err(e)) => Err(e),
        Err(_) => Err(anyhow!("{}", after_turn_failed(name, bound))),
    }
}

/// `--after-turn` timeout message.
fn after_turn_failed(name: &str, bound: std::time::Duration) -> String {
    format!(
        "{name}: step `wait for the running turn` gave up: its turn did not end within {}s \
         (--timeout); nothing moved. Try again later, raise --timeout, or pass --interrupt",
        bound.as_secs()
    )
}

/// Post-commit wait for the chat to list reachable on the target (`await_arrival`), and its
/// poll. A live link lists it in a poll or two; the bound covers a reconnecting link. An offline
/// link (failed, removed, token refused) ends it at once (`link_gone`) instead of costing 5 s.
const ARRIVAL_WAIT: std::time::Duration = std::time::Duration::from_secs(5);
const ARRIVAL_POLL: std::time::Duration = std::time::Duration::from_millis(50);

/// Key of the moved chat on `target` (`Hub::rows_by_key`): `TARGET/ID`, bare id only when
/// the target is here; for a peer the bare id is the source's closed row.
fn arrival_key(target: &Target, there: &str) -> String {
    if target.ssh.is_empty() { there.to_owned() } else { format!("{}/{there}", target.name) }
}

/// Whether `reply` lists `id` as a live peer row: not `stale`, `peerState` connected or
/// degraded (`cli/ls_table.rs`). `Err`: why not.
fn arrived(reply: &Value, id: &str) -> Result<(), String> {
    let rows = reply.get("rows").and_then(Value::as_array).into_iter().flatten();
    let mut why = "not listed here yet".to_owned();
    for row in rows
        .filter(|r| r.is_object())
        .filter(|r| r.get("sessionId").and_then(Value::as_str).is_none_or(|s| s == id))
    {
        let state = row.get("peerState").and_then(Value::as_str);
        if row.get("peer").and_then(Value::as_str).is_none_or(str::is_empty) {
            if row.get("status").and_then(Value::as_str) != Some("closed") {
                return Ok(());
            }
            why = "listed here as closed".to_owned();
        } else if row.get("stale").and_then(Value::as_bool) == Some(true) {
            why = format!("listed as its last-known copy (peer {})", state.unwrap_or("down"));
        } else if let Some(s) = state.filter(|s| !matches!(*s, "connected" | "degraded")) {
            why = format!("peer {s}");
        } else {
            return Ok(());
        }
    }
    Err(why)
}

/// Why peer `name` can't list the chat in time: offline, removed, token refused or too old.
/// None while up or reconnecting.
fn link_gone(peers: &Value, name: &str) -> Option<String> {
    let peer = peers
        .get("peers")
        .and_then(Value::as_array)?
        .iter()
        .find(|p| p.get("name").and_then(Value::as_str) == Some(name))?;
    let link = peer.get("link").or_else(|| peer.get("state")).and_then(Value::as_str)?;
    if !matches!(link, "offline" | "authFailed" | "updateRequired") {
        return None;
    }
    Some(match peer.get("error").and_then(Value::as_str) {
        Some(error) => format!("peer {link}: {error}"),
        None => format!("peer {link}"),
    })
}

/// Waits up to `bound`, one request per `poll`, until `observer` lists every chat of `there`
/// reachable (`arrived`); else `ls` shows it unknown though it runs. Returns the ids still
/// missing, each with why.
async fn await_arrival(
    observer: &Client,
    entries: &[(String, String)],
    bound: std::time::Duration,
    poll: std::time::Duration,
) -> Vec<(String, String)> {
    let deadline = tokio::time::Instant::now() + bound;
    let mut left = entries.to_vec();
    // Chats already named late because their peer link is offline.
    let mut done: Vec<(String, String)> = Vec::new();
    loop {
        let keys: Vec<&str> = left.iter().map(|(key, _)| key.as_str()).collect();
        let reply = observer
            .request(method::MUX_INFO, json!({"sessionIds": keys, "row": true}))
            .await
            .map_err(|e| format!("{e:#}"));
        let mut late = Vec::new();
        for (key, id) in &left {
            let why = match &reply {
                Ok(r) => arrived(r, id).err(),
                Err(e) => Some(e.clone()),
            };
            if let Some(why) = why {
                late.push((key.clone(), id.clone(), why));
            }
        }
        if late.is_empty() || tokio::time::Instant::now() + poll > deadline {
            return done
                .into_iter()
                .chain(late.into_iter().map(|(_, id, why)| (id, why)))
                .collect();
        }
        // Offline peer link: fail now.
        let mut gone = Vec::new();
        if late.iter().any(|(key, _, _)| key.contains('/'))
            && let Ok(peers) = observer.request("_acpmux/peers", json!({})).await
        {
            late.retain(|(key, id, _)| {
                let peer = key.split_once('/').map(|(peer, _)| peer);
                match peer.and_then(|peer| link_gone(&peers, peer)) {
                    Some(why) => {
                        gone.push((id.clone(), why));
                        false
                    }
                    None => true,
                }
            });
        }
        done.extend(gone);
        if late.is_empty() {
            return done;
        }
        left = late.into_iter().map(|(key, id, _)| (key, id)).collect();
        tokio::time::sleep(poll).await;
    }
}

/// Wait until each moved chat lists reachable (item D); one missing at the bound is named,
/// still moved.
async fn settle_arrivals(observer: &Client, outcomes: &mut [Outcome]) {
    let there: Vec<(String, String)> = outcomes
        .iter()
        .filter(|o| o.moved)
        .filter_map(|o| Some((o.arrival_key.clone()?, o.there.clone()?)))
        .collect();
    let who = match there.as_slice() {
        [] => return,
        [(_, id)] => outcomes
            .iter()
            .find(|o| o.there.as_deref() == Some(id.as_str()))
            .map_or_else(|| id.clone(), |o| o.name.clone()),
        many => format!("{} chats", many.len()),
    };
    let step = "waiting until this machine lists it reachable where it went";
    let late =
        waiting(&who, step, await_arrival(observer, &there, ARRIVAL_WAIT, ARRIVAL_POLL)).await;
    for o in outcomes.iter_mut().filter(|o| o.moved && o.arrival_key.is_some()) {
        let why = late.iter().find(|(id, _)| o.there.as_deref() == Some(id.as_str()));
        o.reachable = Some(why.is_none());
        if let Some((_, why)) = why {
            eprintln!(
                "move: {}: moved to {}, but this machine does not list it reachable there \
                 ({why}); it runs there, and `acpmux ls` shows it once the link is up",
                o.name,
                o.host.as_deref().unwrap_or("?"),
            );
        }
    }
}

pub(crate) struct MoveArgs {
    pub sessions: Vec<String>,
    pub host: String,
    pub all_idle: bool,
    pub interrupt: bool,
    /// `--after-turn`: move after the turn.
    pub after_turn: bool,
    /// `--timeout` for `after_turn`.
    pub turn_timeout: std::time::Duration,
    pub leave_dirty: bool,
    /// `--carry-changes` (`session_move_carry.rs`).
    pub carry_changes: bool,
    pub cwd: Option<String>,
    pub dry_run: bool,
    /// `session resume`: held queue runs there, via the move's connection.
    pub resume_there: bool,
    /// `--slow-ok`: allow copies estimated past [`SLOW_COPY`] (else skipped/refused).
    pub slow_ok: bool,
    /// `--from MACHINE`: chats on that ssh peer; this machine drives both ends, which need not
    /// reach each other. `--machine local` brings one here.
    pub from: Option<String>,
    /// `--from-snapshot`: start from the local copy (`session_move_snapshot.rs`).
    pub from_snapshot: bool,
    /// `--as HARNESS`: target's harness.
    pub as_harness: Option<String>,
    /// See `session_move_secret_offer.rs`.
    pub send_env: Vec<String>,
}

/// Chats' home: here, or (`--from`) an ssh peer via a forward.
#[derive(Clone, Debug)]
pub(crate) enum Source {
    Here,
    /// `socket`: daemon's (`move_end.rs`).
    Peer {
        name: String,
        ssh: String,
        socket: String,
    },
}

impl Source {
    fn ssh(&self) -> Option<&str> {
        match self {
            Source::Here => None,
            Source::Peer { ssh, .. } => Some(ssh),
        }
    }

    /// How a move reaches the chats' daemon again when its connection drops.
    fn reach(&self) -> Option<Reach> {
        match self {
            Source::Here => std::path::absolute(crate::config::socket_path())
                .ok()
                .map(|path| Reach::Socket { path }),
            Source::Peer { ssh, socket, .. } => {
                Some(Reach::Ssh { host: ssh.clone(), socket: socket.clone() })
            }
        }
    }
}

/// `local` or this machine's name; only for `--from` moves.
pub(crate) fn names_here(host: &str, here: &str) -> bool {
    host.eq_ignore_ascii_case("local") || host.eq_ignore_ascii_case(here)
}

/// One chat's outcome, as printed and in `--json`.
struct Outcome {
    session: String,
    name: String,
    host: Option<String>,
    cwd: Option<String>,
    moved: bool,
    /// The chat's id on the target, once moved.
    there: Option<String>,
    /// The key this machine uses to list the moved chat on its target.
    arrival_key: Option<String>,
    /// Listed reachable at the end (`await_arrival`): sends go at once.
    reachable: Option<bool>,
    /// `resume_there`: queue ran, or why not.
    resumed: Result<bool, String>,
    /// With `--carry-changes`: what was carried (`Carry::record`).
    carried: Option<Value>,
    error: Option<String>,
    error_code: Option<&'static str>,
    preflight: preflight::Preflight,
    /// Interrupted work (`session_move_interrupts.rs`); None: old daemon.
    interrupts: Option<Value>,
    /// Env lacking (`target_ask`, RFD 0181 B7).
    env_lacking: Vec<String>,
}

impl Outcome {
    /// The chat `key` before any step ran: not moved, no error yet.
    fn new(key: &str) -> Self {
        Outcome {
            session: key.to_owned(),
            name: key.to_owned(),
            host: None,
            cwd: None,
            moved: false,
            there: None,
            arrival_key: None,
            reachable: None,
            resumed: Ok(false),
            carried: None,
            error: None,
            error_code: None,
            preflight: preflight::Preflight::default(),
            interrupts: None,
            env_lacking: Vec::new(),
        }
    }
}

pub(super) async fn run(mut args: MoveArgs, json_out: bool) -> Result<()> {
    if args.from_snapshot {
        return snapshot::run(args, json_out).await;
    }
    let local = connect(true).await?;
    // Reclaim dead clients' moves first.
    super::move_end::reclaim_dead_moves(&super::move_end::journal_dir()).await;
    let peers = local.request("_acpmux/peers", json!({})).await?;
    let here = crate::pairing::machine_name();
    // Hub-only `--from`: move as `MACHINE/ID` via `hub::ask_holder`.
    if let Some(from) = args.from.clone()
        && !args.all_idle
        && !names_here(&from, &here)
        && peer_ssh(&peers, &from).is_none()
        && hub::resolve(&local, &from).await.is_ok()
    {
        from_hub_machine(&mut args, &from);
    }
    // `--from`: peer daemon via forward.
    let (src, source, home, _src_forward) = match &args.from {
        None => {
            let home =
                dirs::home_dir().ok_or_else(|| anyhow!("this machine has no home folder"))?;
            (local.clone(), Source::Here, home, None)
        }
        Some(from) => {
            let ssh = peer_ssh(&peers, from).ok_or_else(|| {
                anyhow!("{from} is not an ssh peer of this daemon (`acpmux machine ls`)")
            })?;
            if names_here(from, &here) {
                bail!("--from {from} is this machine: leave --from out");
            }
            let about = tokio::task::spawn_blocking({
                let ssh = ssh.clone();
                move || about(&ssh)
            })
            .await??;
            let forward = Forward::open(&ssh, &about.socket).await?;
            let client = Client::connect(&forward.local).await?;
            let source = Source::Peer { name: from.clone(), ssh, socket: about.socket.clone() };
            (client, source, PathBuf::from(&about.home), Some(forward))
        }
    };
    let ids = if args.all_idle { idle_chats(&src).await? } else { args.sessions.clone() };
    if ids.is_empty() {
        bail!("no chat to move: name one or more, or pass --all-idle");
    }
    let mut holders = Vec::with_capacity(ids.len());
    for key in &ids {
        holders.push(if matches!(source, Source::Here) && !args.all_idle {
            hub::holder(&local, key, &here, &peers).await?
        } else {
            None
        });
    }
    if holders.iter().any(Option::is_some)
        && (args.cwd.is_some()
            || args.dry_run
            || args.carry_changes
            || args.leave_dirty
            || args.host == "auto")
    {
        bail!(
            "a move from a hub machine needs a named target or local and supports --after-turn, --interrupt and --timeout"
        );
    }
    let drive_here = holders.iter().any(Option::is_none);
    if drive_here && matches!(source, Source::Here) && names_here(&args.host, &here) {
        bail!("the chats are on this machine already: name another machine");
    }
    let hub_target = if drive_here
        && matches!(source, Source::Here)
        && args.host != "auto"
        && peer_ssh(&peers, &args.host).is_none()
    {
        if args.carry_changes {
            bail!("--carry-changes does not go through the team hub yet: commit, or --leave-dirty");
        }
        // Hub's reason inline (`{}` hides it): "not listed" ≠ "not read yet".
        Some(hub::resolve(&src, &args.host).await.map_err(|e| hub::unlisted(&args.host, &e))?)
    } else {
        None
    };
    let mut targets = if drive_here && hub_target.is_none() {
        let here_target = match &source {
            Source::Peer { .. } if names_here(&args.host, &here) => Some(Target {
                name: here.clone(),
                ssh: String::new(),
                probed: Some(local_daemon()?),
            }),
            _ => None,
        };
        let mut targets = Targets::with_here(&args.host, &peers, here_target)?;
        targets.observer = Some(local.clone());
        targets.exclude_source(&source, crate::placement::load_registry().as_ref())?;
        Some(targets)
    } else {
        None
    };
    let from_holder = holders.iter().any(Option::is_some);
    if let Some(why) = secret_offer::refusal(&args.send_env, from_holder, |k| std::env::var(k).ok())
    {
        bail!(why);
    }
    let mut outcomes = Vec::new();
    let mut rows = Vec::new();
    let mut hub_outcomes = Vec::new();
    for (key, holder) in ids.iter().zip(holders) {
        let row = if let Some((holder, session)) = holder {
            hub::ask_holder(&local, &holder, &session, &args, &here).await
        } else if let Some(target) = &hub_target {
            hub::one(&src, key, &args, &home, target).await
        } else {
            let targets = targets.as_mut().context("missing move target")?;
            let o = move_one_from(&src, &source, key, &args, &home, targets).await;
            if !json_out {
                print_outcome(&o, args.dry_run);
            }
            outcomes.push(o);
            continue;
        };
        if json_out {
            rows.push(serde_json::to_value(&row)?);
        }
        let outcome = row.into_outcome();
        if !json_out {
            let host = outcome.host.as_deref().unwrap_or_default();
            if let Some(line) = target_ask::lacking_text(&outcome.name, host, &outcome.env_lacking)
            {
                eprintln!("{line}");
            }
            print_outcome(&outcome, args.dry_run);
        }
        hub_outcomes.push(outcome);
    }
    if !args.dry_run {
        let observer = targets.as_ref().and_then(|t| t.observer.as_deref()).unwrap_or(&src);
        settle_arrivals(observer, &mut outcomes).await;
    }
    if json_out {
        let local_rows: Vec<Value> = outcomes
            .iter()
            .map(|o| {
                json!({"sessionId": o.session, "name": o.name, "host": o.host, "cwd": o.cwd,
                       "moved": o.moved, "dryRun": args.dry_run, "carried": o.carried,
                       "error": o.error, "errorCode": o.error_code,
                       "preflight": o.preflight, "interrupts": o.interrupts, "envLacking": o.env_lacking, "targetSessionId": o.there, "reachable": o.reachable})
            })
            .collect();
        rows.splice(0..0, local_rows);
    }
    outcomes.extend(hub_outcomes);
    if json_out {
        let failed = outcomes.iter().filter(|o| o.error.is_some()).count();
        print_json(&json!({"moves": rows, "failed": failed}));
    }
    match not_moved(&outcomes) {
        Some(e) => Err(e.into()),
        None => Ok(()),
    }
}

/// Error when any chat did not move: each and why, in the message and `data.failed`
/// (`--json`), not just "1 of 1 chats did not move".
fn not_moved(outcomes: &[Outcome]) -> Option<crate::cli::errors::AppError> {
    let failed: Vec<&Outcome> = outcomes.iter().filter(|o| o.error.is_some()).collect();
    if failed.is_empty() {
        return None;
    }
    let reasons: Vec<String> = failed
        .iter()
        .map(|o| format!("{} ({}): {}", o.name, o.session, o.error.as_deref().unwrap_or("")))
        .collect();
    let rows: Vec<Value> = failed
        .iter()
        .map(|o| {
            json!({"session": o.session, "name": o.name, "host": o.host,
                   "reason": o.error, "errorCode": o.error_code})
        })
        .collect();
    let message = format!(
        "{} of {} chats did not move: {}",
        failed.len(),
        outcomes.len(),
        reasons.join("; ")
    );
    let code = crate::cli::errors::Code::Runtime;
    Some(
        crate::cli::errors::AppError::new(code, "not_moved", message)
            .with_data(json!({"failed": rows})),
    )
}

fn print_outcome(o: &Outcome, dry_run: bool) {
    let host = o.host.as_deref().unwrap_or("?");
    let cwd = o.cwd.as_deref().unwrap_or("?");
    match &o.error {
        Some(e) => eprintln!("{} ({}): not moved: {e}", o.name, o.session),
        None if dry_run => println!("{} ({}): would move to {host} in {cwd}", o.name, o.session),
        None => println!("{} ({}): moved to {host} in {cwd}{}", o.name, o.session, carried_text(o)),
    }
}

/// e.g. `, with N uncommitted files`.
fn carried_text(o: &Outcome) -> String {
    let Some(c) = &o.carried else { return String::new() };
    let files = c.get("files").and_then(Value::as_u64).unwrap_or(0);
    let left: Vec<&str> = c
        .get("leftOut")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|l| l.get("path").and_then(Value::as_str))
        .collect();
    let left =
        if left.is_empty() { String::new() } else { format!(" (left here: {})", left.join(", ")) };
    format!(", with {files} uncommitted file{}{left}", if files == 1 { "" } else { "s" })
}

/// `--abort`: end stale moves now (`_acpmux/transfer_end_stale`).
pub(super) async fn end_stale(
    sessions: &[String],
    from: Option<&str>,
    take_back: bool,
    json_out: bool,
) -> Result<()> {
    if sessions.is_empty() {
        bail!("name the chats whose move to end");
    }
    let local = connect(true).await?;
    let (src, _forward) = match from {
        None => (local, None),
        Some(from) => {
            let peers = local.request("_acpmux/peers", json!({})).await?;
            let ssh = peer_ssh(&peers, from).ok_or_else(|| {
                anyhow!("{from} is not an ssh peer of this daemon (`acpmux machine ls`)")
            })?;
            let about = tokio::task::spawn_blocking({
                let ssh = ssh.clone();
                move || about(&ssh)
            })
            .await??;
            let forward = Forward::open(&ssh, &about.socket).await?;
            (Client::connect(&forward.local).await?, Some(forward))
        }
    };
    let mut rows = Vec::new();
    let mut failed = 0;
    for key in sessions {
        let ended = match resolve_id(&src, key).await {
            Ok(id) => {
                let ask = if take_back {
                    json!({"sessionId": id, "takeBack": true})
                } else {
                    json!({"sessionId": id})
                };
                src.request("_acpmux/transfer_end_stale", ask).await
            }
            Err(e) => Err(e),
        };
        match ended {
            Ok(v) => {
                if !json_out {
                    println!(
                        "{key}: move {} ended: {}",
                        v.get("transferId").and_then(Value::as_str).unwrap_or("?"),
                        v.get("ended").and_then(Value::as_str).unwrap_or("?")
                    );
                }
                rows.push(v);
            }
            Err(e) => {
                failed += 1;
                if !json_out {
                    eprintln!("{key}: not ended: {e:#}");
                }
                rows.push(json!({"sessionId": key, "error": format!("{e:#}")}));
            }
        }
    }
    if json_out {
        print_json(&json!({"ended": rows, "failed": failed}));
    }
    if failed > 0 {
        bail!("{failed} of {} moves were not ended", sessions.len());
    }
    Ok(())
}

/// `move_off_interactive` result: peer, `HOST/ID`, held queue ran (`Err`: why not).
pub(crate) struct MovedOff {
    pub host: String,
    pub routed: String,
    pub resumed: Result<bool, String>,
}

/// `session resume`: move `id` off as `--host auto` would. `Err`: not moved, chat intact.
pub(crate) async fn move_off_interactive(src: &Client, id: &str) -> Result<MovedOff> {
    move_auto(src, id, true).await
}

/// Moves idle `id` off as `--host auto`, unasked (`hub/auto_evacuate.rs`). `Err`: not
/// moved; the chat stays.
pub(crate) async fn move_auto(src: &Client, id: &str, resume_there: bool) -> Result<MovedOff> {
    let args = MoveArgs {
        sessions: vec![id.to_owned()],
        host: "auto".into(),
        all_idle: false,
        interrupt: false,
        after_turn: false,
        turn_timeout: DEFAULT_TURN_TIMEOUT,
        leave_dirty: false,
        carry_changes: false,
        cwd: None,
        dry_run: false,
        resume_there,
        from: None,
        slow_ok: false,
        from_snapshot: false,
        as_harness: None,
        send_env: Vec::new(),
    };
    let peers = src.request("_acpmux/peers", json!({})).await?;
    let mut targets = Targets::new(&args.host, &peers)?;
    let home = dirs::home_dir().ok_or_else(|| anyhow!("this machine has no home folder"))?;
    let mut o = move_one(src, id, &args, &home, &mut targets).await;
    settle_arrivals(src, std::slice::from_mut(&mut o)).await;
    if let Some(e) = o.error {
        bail!("{e}");
    }
    let (Some(host), Some(there)) = (o.host, o.there) else {
        bail!("the move gave no host and id for the chat there");
    };
    Ok(MovedOff { routed: format!("{host}/{there}"), host, resumed: o.resumed })
}

/// Open chats not running or moving.
async fn idle_chats(src: &Client) -> Result<Vec<String>> {
    let list = src.whole_list(method::MUX_SESSIONS, json!({})).await?;
    let rows = list.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default();
    Ok(rows
        .iter()
        .filter(|s| s.get("peer").is_none_or(Value::is_null))
        .filter(|s| matches!(s.get("status").and_then(Value::as_str), Some("idle" | "ready")))
        .filter(|s| {
            s.get("turn").is_none_or(Value::is_null)
                && s.get("moving").and_then(Value::as_bool) != Some(true)
        })
        .filter(|s| s.get("movedTo").is_none_or(Value::is_null))
        .filter_map(|s| s.get("sessionId").and_then(Value::as_str).map(str::to_owned))
        .collect())
}

async fn move_one(
    src: &Client,
    key: &str,
    args: &MoveArgs,
    home: &Path,
    targets: &mut Targets,
) -> Outcome {
    move_one_from(src, &Source::Here, key, args, home, targets).await
}

async fn move_one_from(
    src: &Client,
    source: &Source,
    key: &str,
    args: &MoveArgs,
    home: &Path,
    targets: &mut Targets,
) -> Outcome {
    let mut o = Outcome::new(key);
    if let Err(e) = move_steps(src, source, key, args, home, targets, &mut o).await {
        o.error = Some(format!("{e:#}"));
    }
    o
}

/// Frozen chat's folder on the target: checkout reread, branch pushed. Returns `movedTo` and
/// `plan::same_folder`; target client from `target_ask::open`.
async fn prepare(
    cwd: &Path,
    home: &Path,
    target: &Target,
    remote: &RemoteDaemon,
    args: &MoveArgs,
    source: &Source,
    o: &mut Outcome,
) -> Result<(Value, bool)> {
    let checkout = checkout_unless_named(cwd, args, source).await?;
    let mut folder = plan::plan_folder(
        cwd,
        home,
        checkout.as_ref(),
        &remote.home,
        args.leave_dirty || args.carry_changes,
        args.cwd.as_deref(),
    )
    .map_err(|e| anyhow!(e))?;
    let mut record = json!({"host": target.name});
    let mut carry = None;
    let mut at = None;
    let mut bundle = None;
    let mut packed: Option<Vec<u8>> = None;
    // The folder's files went (`packed` is moved into the unpack below).
    let mut packed_files = false;
    // Target commit, dirty flag, source checkout top.
    let mut base: Option<(String, bool, PathBuf)> = None;
    if let (Folder::Bundle { branch, dirty, .. }, Some(c)) = (&folder, &checkout) {
        // No origin: the repository goes itself, read after the freeze.
        let read = tokio::task::spawn_blocking({
            let (top, ssh) = (c.top.clone(), source.ssh().map(str::to_owned));
            move || read_bundle(ssh.as_deref(), &top)
        })
        .await??;
        record.set("branch", json!(branch));
        record.set("commit", json!(read.0));
        record.set("bundled", json!(true));
        base = Some((read.0.clone(), *dirty, c.top.clone()));
        bundle = Some(read);
    }
    if let (Folder::Plain { .. }, None, None) = (&folder, &checkout, &args.cwd) {
        // No checkout or named folder: copy files (not home).
        if cwd != home {
            let read = tokio::task::spawn_blocking({
                let (dir, ssh) = (cwd.to_path_buf(), source.ssh().map(str::to_owned));
                move || files::pack_folder(ssh.as_deref(), &dir)
            })
            .await??;
            match read {
                files::Packed::Files(bytes) => {
                    record.set("filesCopied", json!(bytes.len()));
                    packed_files = true;
                    packed = Some(bytes);
                }
                files::Packed::TooBig(n) => bail!(
                    "{} is {n} bytes packed, over the {} a move carries: pass --cwd to run the chat in a folder that is already there, or send the folder with `cmux link seed`",
                    cwd.display(),
                    files::MAX_BYTES
                ),
                files::Packed::Missing => {}
            }
        }
    }
    if let (Folder::Worktree { branch, dirty, snapshot, .. }, Some(c)) = (&mut folder, &checkout) {
        // Shared branch: push HEAD to a move ref; target checks out detached.
        let dest = if *snapshot { snapshot_ref() } else { format!("refs/heads/{branch}") };
        let (dest, commit) = tokio::task::spawn_blocking({
            let (top, dest, ssh) = (c.top.clone(), dest.clone(), source.ssh().map(str::to_owned));
            let lane = lane_of(&o.name);
            let prefix = branch_prefix();
            move || {
                push_or_prefixed(&dest, prefix.as_deref(), |to| match &ssh {
                    None => push_branch(&top, to, lane.as_deref()),
                    Some(ssh) => push_branch_on(ssh, &top, to, lane.as_deref()),
                })
            }
        })
        .await??;
        if let Some(lane_branch) =
            dest.strip_prefix("refs/heads/").filter(|b| *b != branch.as_str())
        {
            record.set("pushedAs", json!(lane_branch));
            *branch = lane_branch.to_owned();
        }
        record.set("branch", json!(branch));
        record.set("commit", json!(commit));
        if *snapshot {
            record.set("snapshotRef", json!(dest));
            record.set("detached", json!(true));
            at = Some((dest, commit.clone(), c.top.clone()));
        }
        base = Some((commit, *dirty, c.top.clone()));
    }
    if let Some((commit, dirty, top)) = base {
        if args.carry_changes {
            // Push even if status looks clean: submodule ignore can hide work.
            let read = tokio::task::spawn_blocking({
                let (top, ssh) = (top.clone(), source.ssh().map(str::to_owned));
                move || match ssh {
                    None => carry::snapshot(&|script, input| run_here(script, input), &top, true),
                    Some(ssh) => carry::snapshot(
                        &|script, input| {
                            crate::cli::hosts::Remote::exec(
                                &crate::cli::hosts::SshRemote(&ssh),
                                script,
                                Some(input),
                            )
                        },
                        &top,
                        false,
                    ),
                }
            })
            .await??;
            carry::check_base(&read, &commit)?;
            record.set("uncommittedCarried", read.record());
            o.carried = Some(read.record());
            carry = Some(read);
        } else if dirty {
            let left_on = match source {
                Source::Here => crate::pairing::machine_name(),
                Source::Peer { name, .. } => name.clone(),
            };
            record.set("uncommittedLeftOn", json!(left_on));
        }
    }
    let there = tokio::task::spawn_blocking({
        let (host, folder) = (target.ssh.clone(), folder.clone());
        let pin = at.as_ref().map(|(r, c, _)| (r.clone(), c.clone()));
        move || match (&folder, bundle) {
            (Folder::Plain { cwd }, None) if packed.is_some() => {
                files::unpack_folder(&host, cwd, packed.as_deref().unwrap_or_default())
            }
            (Folder::Bundle { top, branch, subdir, .. }, Some((commit, bytes))) => {
                unbundle_folder(&host, top, branch, subdir, &commit, &bytes)
            }
            _ => {
                prepare_folder(&host, &folder, pin.as_ref().map(|(r, c)| (r.as_str(), c.as_str())))
            }
        }
    })
    .await;
    if let Some((dest, _, top)) = at {
        // Drop the move's ref from origin.
        let (ssh, lane) = (source.ssh().map(str::to_owned), lane_of(&o.name));
        let _ = tokio::task::spawn_blocking(move || match ssh {
            None => drop_ref(&top, &dest, lane.as_deref()),
            Some(ssh) => drop_ref_on(&ssh, &top, &dest, lane.as_deref()),
        })
        .await;
    }
    let there = there??;
    if let Some(carry) = carry.filter(|c| {
        !c.patch.is_empty() || !c.staged_patch.is_empty() || !c.intent_to_add.is_empty()
    }) {
        tokio::task::spawn_blocking({
            let (host, there) = (target.ssh.clone(), there.clone());
            move || apply_carry(&host, &there, &carry)
        })
        .await??;
    }
    o.cwd = Some(there.clone());
    record.set("cwd", json!(there));
    let same = plan::same_folder(&folder, args.cwd.is_some(), packed_files, args.carry_changes);
    Ok((record, same))
}

/// `cwd`'s checkout, unless `--cwd` is named.
async fn checkout_unless_named(
    cwd: &Path,
    args: &MoveArgs,
    source: &Source,
) -> Result<Option<Checkout>> {
    if args.cwd.is_some() {
        return Ok(None);
    }
    let cwd = cwd.to_path_buf();
    let ssh = source.ssh().map(str::to_owned);
    tokio::task::spawn_blocking(move || match ssh {
        None => checkout_of(&cwd),
        Some(ssh) => checkout_on(&ssh, &cwd),
    })
    .await?
}

/// Reads a source checkout (`--from`): folder on stdin; prints `none`, or `top`, `branch`,
/// `origin`, `default` and `dirty` lines. Exit 3: status failed.
const CHECKOUT_SCRIPT: &str = r#"read -r d || exit 2
top=$(git -c core.fsmonitor=false -C "$d" rev-parse --show-toplevel 2>/dev/null) || { echo none; exit 0; }
[ -n "$top" ] || { echo none; exit 0; }
top=$(cd -- "$top" && pwd -P) || exit 2
if ! git -C "$top" remote get-url origin >/dev/null 2>&1 && ! git -C "$top" rev-parse --verify -q HEAD >/dev/null; then echo none; exit 0; fi
printf 'top\t%s\n' "$top"
printf 'branch\t%s\n' "$(git -C "$top" symbolic-ref -q --short HEAD 2>/dev/null)"
printf 'origin\t%s\n' "$(git -C "$top" remote get-url origin 2>/dev/null)"
printf 'default\t%s\n' "$(git -C "$top" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)"
s=$(git -c core.fsmonitor=false -C "$top" status --porcelain --untracked-files=normal) || exit 3
if [ -n "$s" ]; then echo dirty; fi"#;

/// [`CHECKOUT_SCRIPT`]'s answer.
pub(crate) fn parse_checkout(stdout: &str) -> Result<Option<Checkout>> {
    let (mut top, mut branch, mut origin, mut dirty) = (None, None, None, false);
    let mut default_branch = None;
    for line in stdout.lines() {
        match line.split_once('\t') {
            Some(("top", v)) if !v.is_empty() => top = Some(PathBuf::from(v)),
            Some(("branch", v)) if !v.is_empty() => branch = Some(v.to_owned()),
            Some(("origin", v)) if !v.is_empty() => origin = Some(v.to_owned()),
            Some(("default", v)) if !v.is_empty() => default_branch = origin_head(v),
            _ if line.trim() == "dirty" => dirty = true,
            _ if line.trim() == "none" => return Ok(None),
            _ => {}
        }
    }
    let top = top.ok_or_else(|| anyhow!("the source answered no checkout folder"))?;
    let text = top.to_string_lossy();
    if !(text.starts_with('/')
        && crate::cli::hosts::plain_path(&text)
        && !text.split('/').any(|c| c == ".."))
    {
        bail!("the source's checkout folder is not a plain path");
    }
    Ok(Some(Checkout { top, branch, origin, dirty, default_branch }))
}

/// `origin/main` → `main`.
fn origin_head(short: &str) -> Option<String> {
    short.trim().strip_prefix("origin/").filter(|b| !b.is_empty()).map(str::to_owned)
}

/// Outside `refs/heads`: hidden, moves no branch.
const SNAPSHOT_REFS: &str = "refs/acpmux/moves/";

/// A fresh ref of [`SNAPSHOT_REFS`] for one move.
fn snapshot_ref() -> String {
    format!("{SNAPSHOT_REFS}{}", uuid::Uuid::now_v7().simple())
}

/// The git checkout `cwd` is in on the ssh host `ssh`, if any.
fn checkout_on(ssh: &str, cwd: &Path) -> Result<Option<Checkout>> {
    let input = format!("{}\n", cwd.display());
    let out = crate::cli::hosts::Remote::exec(
        &crate::cli::hosts::SshRemote(ssh),
        CHECKOUT_SCRIPT,
        Some(input.as_bytes()),
    )?;
    if !out.ok {
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("reading the checkout of {} on {ssh} failed: {last}", cwd.display());
    }
    parse_checkout(&out.stdout)
}

/// Name the lane ([`lane_of`]); drop lane-gh's service identity.
fn named(command: &mut StdCommand, lane: Option<&str>) {
    if let Some(lane) = lane {
        command.env("LANE_GH_LANE", lane).env_remove("LANE_GH_SERVICE");
    }
}

/// [`PUSH_SCRIPT`] stdin: top, ref, lane.
fn script_input(top: &Path, dest: &str, lane: Option<&str>) -> String {
    format!("{}\n{dest}\n{}\n", top.display(), lane.unwrap_or_default())
}

/// Pushes HEAD unforced on a source; stdin: checkout, full ref (`refs/heads/BRANCH` or
/// [`SNAPSHOT_REFS`]), lane ([`named`], `[A-Za-z0-9._-]`). Prints the commit.
pub(crate) const PUSH_SCRIPT: &str = r#"read -r top; read -r dest; read -r lane || lane=""
case "$lane" in "") ;; *[!A-Za-z0-9._-]*) exit 2;; *) LANE_GH_LANE=$lane; export LANE_GH_LANE; unset LANE_GH_SERVICE;; esac
case "$dest" in refs/heads/*|refs/acpmux/moves/*) ;; *) exit 2;; esac
head=$(git -C "$top" rev-parse HEAD) || exit 2
git -C "$top" push --quiet origin "HEAD:$dest" || exit 3
printf '%s\n' "$head""#;

/// Deletes a [`SNAPSHOT_REFS`] ref on origin, best effort.
const DROP_REF_SCRIPT: &str = r#"read -r top; read -r dest; read -r lane || lane=""
case "$lane" in "") ;; *[!A-Za-z0-9._-]*) exit 2;; *) LANE_GH_LANE=$lane; export LANE_GH_LANE; unset LANE_GH_SERVICE;; esac
case "$dest" in refs/acpmux/moves/*) ;; *) exit 2;; esac
git -C "$top" push --quiet origin ":$dest""#;

/// Best-effort [`DROP_REF_SCRIPT`] here.
fn drop_ref(top: &Path, dest: &str, lane: Option<&str>) {
    let input = script_input(top, dest, lane);
    let _ = run_here(DROP_REF_SCRIPT, input.as_bytes());
}

/// [`drop_ref`] on the ssh host `ssh`.
fn drop_ref_on(ssh: &str, top: &Path, dest: &str, lane: Option<&str>) {
    let input = script_input(top, dest, lane);
    let _ = crate::cli::hosts::Remote::exec(
        &crate::cli::hosts::SshRemote(ssh),
        DROP_REF_SCRIPT,
        Some(input.as_bytes()),
    );
}

/// [`push_branch`] on the ssh host `ssh`.
fn push_branch_on(ssh: &str, top: &Path, dest: &str, lane: Option<&str>) -> Result<String> {
    let branch = dest.strip_prefix("refs/heads/").unwrap_or(dest);
    let input = script_input(top, dest, lane);
    let out = crate::cli::hosts::Remote::exec(
        &crate::cli::hosts::SshRemote(ssh),
        PUSH_SCRIPT,
        Some(input.as_bytes()),
    )?;
    let head = out.stdout.lines().last().unwrap_or_default().trim().to_owned();
    if !out.ok || head.len() < 40 {
        let why = push_refusal(&out.stderr);
        bail!("pushing {branch} to origin on {ssh} failed (it may have moved on there): {why}");
    }
    Ok(head)
}

/// Applies `carry` at `there` on `host` (empty: here).
fn apply_carry(host: &str, there: &str, carry: &Carry) -> Result<()> {
    let input = carry::apply_input(there, carry)?;
    let out = if host.is_empty() {
        run_here(carry::APPLY_SCRIPT, &input)?
    } else {
        crate::cli::hosts::Remote::exec(
            &crate::cli::hosts::SshRemote(host),
            carry::APPLY_SCRIPT,
            Some(&input),
        )?
    };
    if !out.ok {
        let host = if host.is_empty() { "this machine" } else { host };
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("its uncommitted changes did not apply in {there} on {host}: {last}");
    }
    Ok(())
}

/// Bundles a no-`origin` checkout (top on stdin): prints HEAD, then base64 bundle. Read-only.
pub(crate) const BUNDLE_SCRIPT: &str = r#"read -r top || exit 2
cd -- "$top" || exit 2
git rev-parse --verify -q HEAD || { echo "it has no commit to carry" >&2; exit 3; }
s=$(mktemp -d) || exit 2
trap 'rm -rf -- "$s"' EXIT
git bundle create "$s/b" --branches --tags 2>"$s/err" || { cat -- "$s/err" >&2; exit 3; }
base64 <"$s/b" | tr -d '\n'
echo"#;

/// Unbundles on the target (stdin: top, branch, commit, subdir, bytes) into a fresh remoteless
/// repo, beside any non-empty folder. Prints the folder.
pub(crate) const UNBUNDLE_SCRIPT: &str = r#"read -r d || exit 2; read -r branch || exit 2; read -r at || exit 2; read -r sub
case "$d" in /*) ;; *) exit 2;; esac
case "$branch" in ""|-*) exit 2;; esac
if [ -e "$d" ] && [ -n "$(ls -A -- "$d" 2>/dev/null)" ]; then
  d=$(mktemp -d "$d.moved.XXXXXX") || exit 1
else
  mkdir -p -- "$d" || exit 1
fi
b=$(mktemp) || exit 1
trap 'rm -f -- "$b"' EXIT
cat >"$b" || exit 1
git init -q -- "$d" >/dev/null || exit 1
git -C "$d" symbolic-ref HEAD "refs/heads/$branch" || exit 1
git -C "$d" fetch -q --update-head-ok "$b" '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' || exit 1
git -C "$d" reset -q --hard || exit 1
head=$(git -C "$d" rev-parse HEAD) || exit 1
if [ "$head" != "$at" ]; then echo "the new repository is at $head, not $at" >&2; exit 4; fi
if [ -n "$sub" ]; then mkdir -p -- "$d/$sub" || exit 1; fi
cd -- "$d/$sub" && pwd -P"#;

/// [`BUNDLE_SCRIPT`] on the source: HEAD and bytes.
fn read_bundle(ssh: Option<&str>, top: &Path) -> Result<(String, Vec<u8>)> {
    let input = format!("{}\n", top.display());
    let out = match ssh {
        None => run_here(BUNDLE_SCRIPT, input.as_bytes())?,
        Some(ssh) => crate::cli::hosts::Remote::exec(
            &crate::cli::hosts::SshRemote(ssh),
            BUNDLE_SCRIPT,
            Some(input.as_bytes()),
        )?,
    };
    parse_bundle(&out).with_context(|| format!("bundling {} (it has no origin)", top.display()))
}

/// [`BUNDLE_SCRIPT`]'s answer: HEAD, then the bundle in base64.
fn parse_bundle(out: &crate::cli::hosts::RemoteOut) -> Result<(String, Vec<u8>)> {
    use base64::Engine as _;
    if !out.ok {
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("{last}");
    }
    let mut lines = out.stdout.lines();
    let head = lines.next().unwrap_or_default().trim().to_owned();
    if head.len() < 40 || !head.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("it answered no HEAD commit");
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(lines.next().unwrap_or_default().trim())?;
    if bytes.is_empty() {
        bail!("it answered an empty bundle");
    }
    Ok((head, bytes))
}

/// [`UNBUNDLE_SCRIPT`] on `host` (empty: here); returns the chat's folder.
fn unbundle_folder(
    host: &str,
    top: &str,
    branch: &str,
    subdir: &str,
    commit: &str,
    bundle: &[u8],
) -> Result<String> {
    let mut input = format!("{top}\n{branch}\n{commit}\n{subdir}\n").into_bytes();
    input.extend_from_slice(bundle);
    let out = if host.is_empty() {
        run_here(UNBUNDLE_SCRIPT, &input)?
    } else {
        crate::cli::hosts::Remote::exec(
            &crate::cli::hosts::SshRemote(host),
            UNBUNDLE_SCRIPT,
            Some(&input),
        )?
    };
    let host = if host.is_empty() { "this machine" } else { host };
    if !out.ok {
        return Err(folder_failure(host, &out));
    }
    let path = out.stdout.lines().last().unwrap_or_default().trim().to_owned();
    if !(path.starts_with('/') && crate::cli::hosts::plain_path(&path)) {
        bail!("{host} answered no plain folder path for the chat");
    }
    Ok(path)
}

/// `--machine local` target.
fn local_daemon() -> Result<RemoteDaemon> {
    let home = dirs::home_dir().ok_or_else(|| anyhow!("this machine has no home folder"))?;
    Ok(RemoteDaemon {
        home: home.to_string_lossy().into_owned(),
        socket: crate::config::socket_path().to_string_lossy().into_owned(),
        disk_free: None,
        harnesses: None,
        rate: None,
        copy_secs: None,
    })
}

/// The ssh destination of the peer `name` in a `_acpmux/peers` answer.
fn peer_ssh(peers: &Value, name: &str) -> Option<String> {
    peers.get("peers").and_then(Value::as_array).into_iter().flatten().find_map(|p| {
        let n = p.get("name").and_then(Value::as_str)?;
        if !n.eq_ignore_ascii_case(name) {
            return None;
        }
        let url = p.get("url").and_then(Value::as_str)?;
        crate::peer::ssh_target(url).ok().map(|t| t.destination)
    })
}

fn sub_text(subdir: &str) -> String {
    if subdir.is_empty() { String::new() } else { format!(", in {subdir}") }
}

/// `git` in `dir`, its trimmed stdout; None when it failed.
fn git(dir: &Path, args: &[&str]) -> Option<String> {
    let out = StdCommand::new("git")
        .arg("-c")
        .arg("core.fsmonitor=false")
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

/// The git checkout `cwd` is in, if any.
fn checkout_of(cwd: &Path) -> Result<Option<Checkout>> {
    let Some(top) = git(cwd, &["rev-parse", "--show-toplevel"]).filter(|t| !t.is_empty()) else {
        return Ok(None);
    };
    let top = PathBuf::from(top);
    let top = top.canonicalize().unwrap_or(top);
    let branch = git(&top, &["symbolic-ref", "-q", "--short", "HEAD"]).filter(|b| !b.is_empty());
    let origin = git(&top, &["remote", "get-url", "origin"]).filter(|u| !u.is_empty());
    // No origin or commit (lane VM home): move as plain folder; bundling refused it and held
    // VMs never drained.
    if origin.is_none() && git(&top, &["rev-parse", "--verify", "-q", "HEAD"]).is_none() {
        return Ok(None);
    }
    let status = git(&top, &["status", "--porcelain", "--untracked-files=normal"])
        .ok_or_else(|| anyhow!("git status failed in {}", top.display()))?;
    let default_branch = git(&top, &["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"])
        .and_then(|h| origin_head(&h));
    Ok(Some(Checkout { top, branch, origin, dirty: !status.is_empty(), default_branch }))
}

/// `before` with branch and dirty state reread: two git calls, not [`checkout_of`]'s six.
fn checkout_refreshed(before: Checkout) -> Result<Checkout> {
    let top = &before.top;
    let branch = git(top, &["symbolic-ref", "-q", "--short", "HEAD"]).filter(|b| !b.is_empty());
    let status = git(top, &["status", "--porcelain", "--untracked-files=normal"])
        .ok_or_else(|| anyhow!("git status failed in {}", top.display()))?;
    Ok(Checkout { branch, dirty: !status.is_empty(), ..before })
}

/// Pushes HEAD to `dest` unforced: a moved-on branch refuses rather than lose work. Names
/// `lane` ([`named`]). Returns the commit.
fn push_branch(top: &Path, dest: &str, lane: Option<&str>) -> Result<String> {
    let branch = dest.strip_prefix("refs/heads/").unwrap_or(dest);
    let head = git(top, &["rev-parse", "HEAD"]).ok_or_else(|| anyhow!("no HEAD commit"))?;
    let mut push = StdCommand::new("git");
    push.arg("-C").arg(top).args(["push", "--quiet", "origin"]).arg(format!("HEAD:{dest}"));
    named(&mut push, lane);
    let out = push.output().context("git push")?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let why = push_refusal(&err);
        bail!("pushing {branch} to origin failed (it may have moved on there): {why}");
    }
    Ok(head)
}

/// Target's home, socket, free disk, harnesses (`None`: unsaid).
#[derive(Clone, Debug)]
struct RemoteDaemon {
    home: String,
    socket: String,
    disk_free: Option<u64>,
    harnesses: Option<Vec<String>>,
    /// Link rate and copy estimate (`session_move_link.rs`); `None`: not probed.
    rate: Option<f64>,
    copy_secs: Option<f64>,
}

impl RemoteDaemon {
    /// Why this target lacks `harness`; a target listing none is left to `transfer_receive`.
    fn lacks(&self, harness: &str) -> Option<String> {
        let listed = self.harnesses.as_ref()?;
        (!harness.is_empty() && !listed.iter().any(|h| h == harness)).then(|| {
            format!("agent {harness:?} is not configured there (`acpmux harness list` there)")
        })
    }
}

/// Asks for [`RemoteDaemon`]: home, daemon status JSON, KiB free (`df -Pk`), harness JSON.
const ABOUT_SCRIPT: &str = r#"PATH="$HOME/.local/bin:$PATH"; printf '%s\n' "$HOME"; acpmux daemon status --json 2>/dev/null | tr -d '\n'; printf '\n'; df -Pk "$HOME" 2>/dev/null | awk 'NR==2{print $4}'; printf '\n'; acpmux harness list --json 2>/dev/null | tr -d '\n'; printf '\n'"#;

/// Parse; plain absolute paths only (argv).
fn parse_about(stdout: &str) -> Result<RemoteDaemon> {
    let mut lines = stdout.lines();
    let home = lines.next().unwrap_or_default().trim().to_owned();
    let status: Value =
        serde_json::from_str(lines.next().unwrap_or_default()).unwrap_or(Value::Null);
    // Never guess the socket (per-build roots).
    let socket = status.get("socket").and_then(Value::as_str).unwrap_or_default().to_owned();
    let plain = |p: &str| p.starts_with('/') && crate::cli::hosts::plain_path(p);
    if !plain(&home) {
        bail!("the target's home is not a plain absolute path");
    }
    if !plain(&socket) {
        bail!("the target daemon's socket is not a plain absolute path (is acpmux running there?)");
    }
    let disk_free =
        lines.next().and_then(|l| l.trim().parse::<u64>().ok()).map(|kib| kib.saturating_mul(1024));
    // Harnesses: first JSON after `df`.
    let harnesses =
        lines.filter_map(|l| serde_json::from_str::<Value>(l.trim()).ok()).find_map(|v| {
            v.get("harnesses").and_then(Value::as_array).map(|rows| {
                rows.iter()
                    .filter_map(|r| r.get("id").and_then(Value::as_str).map(str::to_owned))
                    .collect::<Vec<_>>()
            })
        });
    Ok(RemoteDaemon { home, socket, disk_free, harnesses, rate: None, copy_secs: None })
}

/// Makes the folder, prints its real path; values via stdin.
const PLAIN_SCRIPT: &str = r#"read -r d || exit 2; mkdir -p -- "$d" && cd -- "$d" && pwd -P"#;
/// Stderr prefix shown even on success.
pub(crate) const FOLDER_NOTE: &str = "acpmux move: ";
/// Snapshot (`ref`, `at`): detached checkout of `at` from origin's `ref`.
pub(crate) const WORKTREE_SCRIPT: &str = r#"read -r repo; read -r branch; read -r url; read -r sub
read -r ref || true; read -r at || true
PATH="$HOME/.local/bin:$PATH"
dir=
if [ -n "$at" ]; then
  short=$(printf '%.12s' "$at")
  if command -v wt >/dev/null 2>&1; then
    out=$(wt new "$repo" --at "$at" --name "move-$short" 2>/dev/null) && dir=$(printf '%s\n' "$out" | tail -n 1)
    if [ -z "$dir" ] || [ ! -d "$dir" ]; then
      dir=
      echo "acpmux move: wt new --at $short failed (wt's mirror has no commit that is on no branch); cloning $url and fetching $ref instead" >&2
    fi
  else
    echo "acpmux move: no wt on PATH; cloning $url and fetching $ref instead" >&2
  fi
  if [ -z "$dir" ]; then
    base="$HOME/Projects/checkouts/$(printf '%s' "$repo" | tr / -)"
    mkdir -p -- "$base" || exit 1
    dir=$(mktemp -d "$base/move-$(printf '%.12s' "$at").XXXXXX") || exit 1
    git clone -q --no-checkout -- "$url" "$dir" || exit 1
    git -C "$dir" fetch -q origin "$ref" || exit 1
    git -C "$dir" -c advice.detachedHead=false checkout -q --detach "$at" || exit 1
  fi
elif command -v wt >/dev/null 2>&1; then
  out=$(wt new "$repo" "$branch") || exit 1
  dir=$(printf '%s\n' "$out" | tail -n 1)
else
  # A fresh clone of its own, never one another chat or lane may be writing in.
  base="$HOME/Projects/checkouts/$(printf '%s' "$repo" | tr / -)"
  mkdir -p -- "$base" || exit 1
  dir=$(mktemp -d "$base/$(printf '%s' "$branch" | tr / -).XXXXXX") || exit 1
  git clone -q --branch "$branch" -- "$url" "$dir" || exit 1
fi
# A sparse checkout may leave the chat's subfolder out: check it out too.
if [ -n "$sub" ] && [ ! -d "$dir/$sub" ]; then
  git -C "$dir" sparse-checkout add -- "$sub" >/dev/null 2>&1 || true
fi
cd -- "$dir/$sub" && pwd -P"#;

/// Makes `folder` on `host` (empty: here); `at` checks out a snapshot detached.
fn prepare_folder(host: &str, folder: &Folder, at: Option<(&str, &str)>) -> Result<String> {
    let (script, input) = match folder {
        Folder::Plain { cwd } => (PLAIN_SCRIPT, format!("{cwd}\n")),
        Folder::Worktree { repo, url, branch, subdir, .. } => {
            let pin = at.map_or_else(String::new, |(r, c)| format!("{r}\n{c}\n"));
            (WORKTREE_SCRIPT, format!("{repo}\n{branch}\n{url}\n{subdir}\n{pin}"))
        }
        // Its bundle comes with it: `unbundle_folder` makes it.
        Folder::Bundle { top, .. } => bail!("{top} is made from its bundle, which was not read"),
    };
    let out = if host.is_empty() {
        run_here(script, input.as_bytes())?
    } else {
        crate::cli::hosts::Remote::exec(
            &crate::cli::hosts::SshRemote(host),
            script,
            Some(input.as_bytes()),
        )?
    };
    let host = if host.is_empty() { "this machine" } else { host };
    if !out.ok {
        return Err(folder_failure(host, &out));
    }
    for note in out.stderr.lines().filter_map(|l| l.strip_prefix(FOLDER_NOTE)) {
        eprintln!("move: {host}: {}", note.trim());
    }
    let path = out.stdout.lines().last().unwrap_or_default().trim().to_owned();
    if !(path.starts_with('/') && crate::cli::hosts::plain_path(&path)) {
        bail!("{host} answered no plain folder path for the chat");
    }
    Ok(path)
}

/// Hub-move target folder here (`hub/transfer_pull.rs`).
pub(crate) fn prepare_folder_here(folder: &Folder) -> Result<String> {
    prepare_folder("", folder, None)
}

/// Remote folder failure: falls back to stdout when ssh leaves stderr empty, and tells a
/// quiet non-zero exit from an empty success.
fn folder_failure(host: &str, out: &crate::cli::hosts::RemoteOut) -> anyhow::Error {
    let detail = out
        .stderr
        .lines()
        .chain(out.stdout.lines())
        .rfind(|line| !line.trim().is_empty())
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .unwrap_or("remote command returned no diagnostic output");
    anyhow!("making the folder on {host} failed (non-zero exit status): {detail}")
}

/// Runs one of the fixed scripts on this machine, `input` on its stdin.
fn run_here(script: &str, input: &[u8]) -> Result<crate::cli::hosts::RemoteOut> {
    use std::io::Write as _;
    let mut child = StdCommand::new("/bin/sh")
        .arg("-c")
        .arg(script)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .context("sh")?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(input)?;
    }
    let out = child.wait_with_output()?;
    Ok(crate::cli::hosts::RemoteOut {
        ok: out.status.success(),
        stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
    })
}

/// A target: name, ssh, and `ABOUT_SCRIPT` answer if asked.
#[derive(Clone)]
struct Target {
    name: String,
    ssh: String,
    probed: Option<RemoteDaemon>,
}

impl Target {
    async fn remote(&self) -> Result<RemoteDaemon> {
        let ssh = self.ssh.clone();
        tokio::task::spawn_blocking(move || about(&ssh)).await?
    }
}

/// [`RemoteDaemon`] over fresh ssh.
fn about(ssh: &str) -> Result<RemoteDaemon> {
    let out =
        crate::cli::hosts::Remote::exec(&crate::cli::hosts::SshRemote(ssh), ABOUT_SCRIPT, None)?;
    if !out.ok {
        let why = out.stderr.lines().filter(|l| !l.trim().is_empty()).collect::<Vec<_>>();
        bail!("ssh to {ssh} failed: {}", why.join("; ").trim());
    }
    parse_about(&out.stdout)
}

/// Named peer, or `auto` pick: one host per checkout, spread.
struct Targets {
    named: Option<String>,
    peers: Vec<(String, String)>,
    by_group: HashMap<PathBuf, Target>,
    placed: HashMap<String, f64>,
    /// Hosts `auto` found it could not reach in this run, and why: not asked again.
    unreachable: HashMap<String, String>,
    /// This machine, when it is the named target (`--machine local` with `--from`).
    here: Option<Target>,
    /// Placement uses this daemon's peers.
    observer: Option<std::sync::Arc<Client>>,
}

impl Targets {
    fn new(host: &str, peers: &Value) -> Result<Self> {
        Self::with_here(host, peers, None)
    }

    /// [`Targets::new`]; `here` for `--machine local`.
    fn with_here(host: &str, peers: &Value, here: Option<Target>) -> Result<Self> {
        let peers: Vec<(String, String)> = peers
            .get("peers")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|p| {
                let name = p.get("name").and_then(Value::as_str)?;
                let url = p.get("url").and_then(Value::as_str)?;
                let t = crate::peer::ssh_target(url).ok()?;
                // The daemon's own socket is reached as the ssh login, not another user.
                Some((name.to_owned(), t.destination))
            })
            .collect();
        if let Some(t) = here {
            return Ok(Self {
                named: Some(t.name.clone()),
                peers,
                by_group: HashMap::new(),
                placed: HashMap::new(),
                unreachable: HashMap::new(),
                here: Some(t),
                observer: None,
            });
        }
        let named = (host != "auto").then(|| host.to_owned());
        if let Some(n) = &named
            && !peers.iter().any(|(p, _)| p.eq_ignore_ascii_case(n))
        {
            bail!("{n} is not an ssh peer of this daemon (`acpmux machine ls`)");
        }
        Ok(Self {
            here: None,
            observer: None,
            named,
            peers,
            by_group: HashMap::new(),
            placed: HashMap::new(),
            unreachable: HashMap::new(),
        })
    }

    /// Source isn't a target, aliases too.
    fn exclude_source(&mut self, source: &Source, registry: Option<&Value>) -> Result<()> {
        let Source::Peer { name, ssh, .. } = source else { return Ok(()) };
        let identity = crate::placement::move_targets::identity;
        let source_id = identity(registry, name);
        let is_source = |peer: &str, endpoint: &str| {
            identity(registry, peer) == source_id || endpoint.eq_ignore_ascii_case(ssh)
        };
        if let Some(named) = &self.named
            && self.peers.iter().any(|(peer, endpoint)| {
                peer.eq_ignore_ascii_case(named) && is_source(peer, endpoint)
            })
        {
            bail!("the chats are on {name} already: name another machine");
        }
        self.peers.retain(|(peer, endpoint)| !is_source(peer, endpoint));
        Ok(())
    }

    fn target(&self, name: &str) -> Option<Target> {
        self.peers.iter().find(|(p, _)| p.eq_ignore_ascii_case(name)).map(|(p, ssh)| Target {
            name: p.clone(),
            ssh: ssh.clone(),
            probed: None,
        })
    }

    /// Target for `harness` in `group`, needing `need` bytes.
    async fn pick(
        &mut self,
        src: &Client,
        group: &Path,
        need: u64,
        harness: &str,
        wire: u64,
    ) -> Result<Target> {
        if let Some(t) = self.by_group.get(group) {
            return Ok(t.clone());
        }
        if let Some(t) = &self.here {
            return Ok(t.clone());
        }
        // Auto skips people's machines (`server/place.rs`).
        let observer = self.observer.as_deref().unwrap_or(src);
        let verdict = observer
            .request(
                "_acpmux/place",
                json!({"work":"agent","offInteractive":true,"outdatedOk":true,"harness":harness}),
            )
            .await?;
        let hosts = verdict.get("hosts").and_then(Value::as_array).cloned().unwrap_or_default();
        // Named hosts too obey `placement::held`.
        let registry = crate::placement::load_registry();
        let held = |name: &str| crate::placement::held(registry.as_ref(), name);
        let target = match &self.named {
            Some(n) => {
                let t = self.target(n).ok_or_else(|| anyhow!("{n} is not an ssh peer"))?;
                if let Some(why) = held(&t.name) {
                    bail!("{} is not a target now: {why}", t.name);
                }
                t
            }
            None => {
                let (order, mut skipped) = ranked(&hosts, &self.placed, |n| {
                    auto_refusal(n, self.target(n).is_some(), registry.as_ref())
                });
                for line in outdated_lines(&hosts, &order) {
                    eprintln!("{line}");
                }
                let tries: Vec<Target> = order.iter().filter_map(|n| self.target(n)).collect();
                let floors: HashMap<String, u64> = tries
                    .iter()
                    .map(|t| {
                        (t.name.clone(), crate::placement::disk_floor(registry.as_ref(), &t.name))
                    })
                    .collect();
                let known = self.unreachable.clone();
                let harness = harness.to_owned();
                let walked = tokio::task::spawn_blocking(move || {
                    walk(
                        &tries,
                        need,
                        &harness,
                        |n| floors.get(n).copied().unwrap_or(0),
                        |t| match known.get(&t.name) {
                            Some(why) => Err(why.clone()),
                            None => about(&t.ssh).map_err(|e| format!("{e:#}")).map(|mut r| {
                                // How long the history's copy takes there (`session_move_link.rs`).
                                if wire > link::PROBE_OVER {
                                    r.rate = link::probe_rate(&t.ssh);
                                    r.copy_secs = r.rate.map(|rate| link::copy_secs(wire, rate));
                                }
                                r
                            }),
                        },
                    )
                })
                .await?;
                skipped.extend(walked.skipped.iter().cloned());
                for (name, why) in &walked.unreachable {
                    self.unreachable.insert(name.clone(), why.clone());
                }
                for (name, why) in &skipped {
                    eprintln!("auto: passed over {name}: {why}");
                }
                if let Some(warning) = &walked.warning {
                    eprintln!("auto: {warning}");
                }
                walked.pick.ok_or_else(|| {
                    anyhow!(
                        "no peer can take a moved chat: {} (`acpmux machine pick`)",
                        if skipped.is_empty() {
                            "none has room".to_owned()
                        } else {
                            skipped
                                .iter()
                                .map(|(n, w)| format!("{n}: {w}"))
                                .collect::<Vec<_>>()
                                .join("; ")
                        }
                    )
                })?
            }
        };
        self.by_group.insert(group.to_path_buf(), target.clone());
        Ok(target)
    }

    fn placed(&mut self, name: &str) {
        *self.placed.entry(name.to_owned()).or_default() += 1.0;
    }
}

/// Why `auto` skips `name`: not an ssh peer, refused by `placement::auto_move_refusal`, or
/// held/reserved (`placement::held`). `None`: eligible.
fn auto_refusal(name: &str, ssh: bool, registry: Option<&Value>) -> Option<String> {
    if !ssh {
        return Some("not an ssh peer of this daemon".to_owned());
    }
    crate::placement::auto_move_refusal(registry, name)
        .map(|why| format!("{why} with --machine {name}"))
        .or_else(|| crate::placement::held(registry, name))
}

/// Refresh hints for `outdated` hosts (`server/place.rs` `outdatedOk`): still ranked; not
/// auto-run since updating restarts its live chats.
fn outdated_lines(hosts: &[Value], order: &[String]) -> Vec<String> {
    order
        .iter()
        .filter_map(|n| {
            let h = hosts.iter().find(|h| h.get("name").and_then(Value::as_str) == Some(n))?;
            (h.get("outdated").and_then(Value::as_bool) == Some(true)).then(|| {
                let refresh = h
                    .get("refresh")
                    .and_then(Value::as_str)
                    .map_or_else(|| crate::placement::refresh_command(n), str::to_owned);
                format!(
                    "auto: {n} runs another acpmux build (a stale disk copy); ranked anyway, \
                     since the move goes over ssh to its own daemon. Not refreshed here (an \
                     update restarts its daemon and the chats on it); refresh it with `{refresh}`"
                )
            })
        })
        .collect()
}

/// Rekeys to `FROM/ID` (hub source).
fn from_hub_machine(args: &mut MoveArgs, from: &str) {
    for key in &mut args.sessions {
        if !key.contains('/') {
            *key = format!("{from}/{key}");
        }
    }
    args.from = None;
}

/// [`walk`]'s result: pick, skips and why, unreachable, disk warning.
#[derive(Default)]
struct Walked {
    pick: Option<Target>,
    skipped: Vec<(String, String)>,
    unreachable: Vec<(String, String)>,
    warning: Option<String>,
}

const GB: f64 = 1e9;

/// Tries `order` until a host answers a fresh ssh (`probe`) with free bytes minus `need` ≥
/// `floor`. Silent hosts are skipped (a connected link says nothing about new ssh). If every
/// answering host is short, the roomiest takes it with a warning; no reading: taken. A host
/// listing harnesses without `harness` is skipped (2026-11-22: auto picked a `claude`-only
/// lane VM and failed with `transfer.harness`).
fn walk(
    order: &[Target],
    need: u64,
    harness: &str,
    floor: impl Fn(&str) -> u64,
    mut probe: impl FnMut(&Target) -> Result<RemoteDaemon, String>,
) -> Walked {
    let mut w = Walked::default();
    let mut short: Vec<(Target, u64)> = Vec::new();
    // Hosts whose copy is estimated past `SLOW_COPY`: taken only when no other is.
    let mut slow: Vec<(Target, f64)> = Vec::new();
    for t in order {
        let remote = match probe(t) {
            Ok(r) => r,
            Err(why) => {
                let why = format!("unreachable from here ({why})");
                w.skipped.push((t.name.clone(), why.clone()));
                w.unreachable.push((t.name.clone(), why));
                continue;
            }
        };
        if let Some(why) = remote.lacks(harness) {
            w.skipped.push((t.name.clone(), why));
            continue;
        }
        if let (Some(secs), Some(rate)) = (remote.copy_secs, remote.rate)
            && secs > SLOW_COPY.as_secs_f64()
        {
            w.skipped.push((
                t.name.clone(),
                format!(
                    "the history's copy would take about {} at {}",
                    super::transfer::live::duration_text(secs),
                    link::rate_text(rate)
                ),
            ));
            slow.push((Target { probed: Some(remote), ..t.clone() }, secs));
            continue;
        }
        let floor = floor(&t.name);
        match remote.disk_free {
            Some(free) if free.saturating_sub(need) < floor => {
                w.skipped.push((
                    t.name.clone(),
                    format!(
                        "{:.1} GB disk free, under its {:.0} GB floor plus this move's {:.1} GB",
                        free as f64 / GB,
                        floor as f64 / GB,
                        need as f64 / GB
                    ),
                ));
                short.push((Target { probed: Some(remote), ..t.clone() }, free));
            }
            _ => {
                w.pick = Some(Target { probed: Some(remote), ..t.clone() });
                return w;
            }
        }
    }
    if let Some((t, free)) = short.into_iter().max_by_key(|(_, free)| *free) {
        w.warning = Some(format!(
            "every host that answers is short of disk for this move; {} takes it anyway \
             ({:.1} GB free): disk floors only warn",
            t.name,
            free as f64 / GB
        ));
        w.pick = Some(t);
        return w;
    }
    // All slow: fastest needs `--slow-ok`.
    if let Some((t, _)) = slow.into_iter().min_by(|a, b| a.1.total_cmp(&b.1)) {
        w.warning =
            Some(format!("every host that answers is slow to copy to; {} is the fastest", t.name));
        w.pick = Some(t);
    }
    w
}

/// The first of [`ranked`]: the host with the most room left.
#[cfg(test)]
pub(crate) fn choose(
    hosts: &[Value],
    placed: &HashMap<String, f64>,
    usable: impl Fn(&str) -> bool,
) -> Option<String> {
    let (order, _) = ranked(hosts, placed, |n| (!usable(n)).then(|| "unusable".to_owned()));
    order.into_iter().next()
}

/// Bytes of `top`'s tracked tree at HEAD; `None` if git fails.
fn tree_bytes(top: &Path) -> Option<u64> {
    let out = StdCommand::new("git")
        .arg("-C")
        .arg(top)
        .args(["ls-tree", "-r", "-l", "-z", "HEAD"])
        .output()
        .ok()?;
    out.status.success().then(|| sum_tree_sizes(&out.stdout))
}

/// Sums `git ls-tree -r -l -z` sizes; submodule `-` is 0.
fn sum_tree_sizes(listing: &[u8]) -> u64 {
    listing
        .split(|b| *b == 0)
        .filter_map(|rec| {
            let head = rec.split(|b| *b == b'\t').next()?;
            let size = std::str::from_utf8(head).ok()?.split_whitespace().nth(3)?;
            size.parse::<u64>().ok()
        })
        .sum()
}

#[cfg(test)]
#[path = "session_move_tests.rs"]
mod tests;

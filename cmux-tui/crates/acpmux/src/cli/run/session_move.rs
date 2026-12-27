//! `acpmux session move SESSION... --host PEER|auto [--after-turn|--interrupt] [--leave-dirty]
//! [--dry-run]`
//! (or `--all-idle` for every idle chat here): moves chats from this machine's daemon to an ssh
//! peer's, with their history, queue and draft, and their folder made there.
//!
//! For each chat, in order, stopping at the first step that fails (nothing after it is done):
//!
//! 1. Refused while it is being moved, once it moved away, or when its folder is gone here
//!    (`session_move_plan.rs` `refusal`). A running turn moves with it: step 3 waits for its
//!    tool calls in flight to end and stops it there, and it goes on on the target
//!    (`transfer.rs` `begin_move_live`); `--after-turn` waits for the turn to end instead,
//!    `--interrupt` stops it at once. A dry run names a running turn (`running_turn`), so its
//!    caller can offer those choices.
//! 2. The target: the peer named, or with `auto` the daemon's placement (`_acpmux/place`) among
//!    the peers, never this machine and never one the registry marks interactive (a machine a
//!    person works at, `placement::interactive`). A host the fleet registry holds (its `hold`, or
//!    a `reservations` entry: `placement::held`) is never a target. With `auto`, each host in
//!    the placement's order is asked over a fresh ssh, best first (`walk`): one that does not
//!    answer (a pool slot with no VM behind a link the daemon still calls connected) is passed
//!    over, and so is one whose free disk, less what the move writes, is under its registry
//!    floor (`placement::disk_floor`), unless every host that answers is: then the one with
//!    the most free takes it with a warning. A host whose daemon has no harness profile for the
//!    chat's agent is passed over too (its `transfer_receive` would refuse it with
//!    `transfer.harness` only after the folder was made there), and a named one is refused
//!    before anything is frozen. Each host passed over is printed with why. Chats in one
//!    checkout go to one host. A named machine no ssh peer names but the team hub lists as one
//!    of the person's moves through the hub instead (`session_move_hub.rs`).
//! 3. The chat is frozen here (`transfer_begin`), so nothing changes its folder or history
//!    while the rest is made; any step below that fails gives it back (`transfer_abort`). When
//!    both daemons list pre-copy, its history is staged on the target first, with no freeze, and
//!    the freeze moves only what followed (`transfer::precopy`, `hub/transfer_precopy.rs`).
//! 4. The folder (`plan_folder`, planned again now that the chat is frozen): a checkout's branch
//!    is pushed to `origin` (never forced) and becomes a fresh worktree of that branch on the
//!    target (`wt new` there when it has `wt`, else a fresh clone of its own under
//!    `~/Projects/checkouts`), the chat's subfolder checked out in it; any other folder under the
//!    home is made at the same path under the target's home; `--cwd` names it outright. With
//!    `--carry-changes` the checkout's uncommitted work is read once the branch is pushed and
//!    applied in the new worktree (`session_move_carry.rs`). A checkout with no `origin` (or one
//!    that is not an owner/name remote) has nowhere to push: its branches and tags go as a `git
//!    bundle` over the move's ssh and become a fresh repository at the same path under the
//!    target's home (`BUNDLE_SCRIPT`,
//!    `UNBUNDLE_SCRIPT`), with no remote added anywhere; its changes go the same way.
//! 5. The rest of the move is `session transfer`'s (`transfer.rs`, `hub/transfer_out.rs`), with
//!    the target daemon's own local socket reached through an `ssh -L` forward
//!    (`ssh_forward.rs`): the bundle is paged across, imported there in its new folder, then
//!    committed here. The source's watch knows the target by its ssh host and socket, so a move
//!    whose client goes away is still ended by asking the target. The
//!    commit records where it went (`movedTo {host, sessionId, cwd, branch, commit}`), and a
//!    moved chat never runs here again (`hub/lifecycle.rs`), so there is one writer. `resolve`
//!    and agent links follow it (`hub/locate.rs`).

/// `eprintln!` for words that another machine may have written.
macro_rules! tell {
    ($($words:tt)*) => { eprintln!("{}", $crate::cli::run::session_move::quiet::shown(&format!($($words)*))) };
}

use super::move_end::{MoveEnd, Reach};
use super::*;
use crate::cli::session_move_carry::{self as carry, Carry};
use crate::placement::move_targets::ranked;
use crate::session_move_plan::{self as plan, Checkout, Folder};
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
#[path = "session_move_look.rs"]
mod look;
#[path = "session_move_pack.rs"]
mod pack;
#[path = "session_move_patch.rs"]
mod patch;
#[path = "session_move_peer.rs"]
mod peer;
#[path = "session_move_private.rs"]
mod private;
#[path = "session_move_quiet.rs"]
mod quiet;
#[path = "session_move_remove.rs"]
mod remove;
#[path = "session_move_watch.rs"]
mod watch;

#[path = "session_move_interrupts.rs"]
mod interrupts;
#[path = "session_move_preflight.rs"]
mod preflight;
#[path = "session_move_progress.rs"]
mod progress;
use link::SLOW_COPY;
#[path = "session_move_cleanup.rs"]
mod cleanup;
#[path = "session_move_data.rs"]
mod data;
#[path = "session_move_files.rs"]
mod files;
#[path = "session_move_folder.rs"]
mod folder;
#[path = "session_move_outcome.rs"]
mod outcome;
use outcome::Outcome;
#[path = "session_move_receipt.rs"]
mod receipt;
use folder::prepare;
#[path = "session_move_lane.rs"]
mod lane;
#[path = "session_move_prestage.rs"]
mod prestage;
#[cfg(test)]
use lane::prefixed_branch;
pub(crate) use lane::{branch_prefix, lane_of, push_or_prefixed, push_refusal};
#[path = "session_move_secret_offer.rs"]
mod secret_offer;
#[path = "session_move_snapshot.rs"]
pub(crate) mod snapshot;
#[path = "session_move_stages.rs"]
mod stages;
#[path = "session_move_steps.rs"]
mod steps;
use steps::move_steps;
#[path = "session_move_target_ask.rs"]
mod target_ask;

/// `--timeout`'s default: the longest an `--after-turn` move waits for the running turn.
pub(crate) use crate::mesh_control::DEFAULT_TURN_TIMEOUT;

/// How often a move that waits on something says what (`waiting`).
const PROGRESS_EVERY: std::time::Duration = std::time::Duration::from_secs(5);

/// `fut`, with a line on stderr every [`PROGRESS_EVERY`] while it runs naming the chat and the
/// step it waits on: no step of a move is silent for longer (a `--cwd --after-turn` move once
/// sat 12 minutes with no output).
async fn waiting<T>(chat: &str, step: &str, fut: impl std::future::Future<Output = T>) -> T {
    progress_every(PROGRESS_EVERY, fut, |secs| {
        tell!("{}{}", progress_line(chat, step, secs), progress::suffix());
    })
    .await
}

/// `move: CHAT: STEP (Ns so far)`.
fn progress_line(chat: &str, step: &str, secs: u64) -> String {
    format!("move: {chat}: {step} ({secs}s so far)")
}

/// Runs `fut`, calling `tick` with the whole seconds waited every `every` until it ends.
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

/// How much longer than `--timeout` this client waits for the daemon's own bounded wait to
/// answer before it gives up itself (a daemon too old to read the bound waits 15 minutes).
const TURN_TIMEOUT_SLACK: std::time::Duration = std::time::Duration::from_secs(10);

/// [`super::transfer::begin_move`] for the chat `name`, every wait said: with `--after-turn`,
/// a line every 5 s naming the turn it waits for, and an end at `args.turn_timeout` that names
/// the chat and the step.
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
        // The daemon's own bound (`hub/transfer_out.rs` `transfer_begin`) ended the wait.
        Ok(Err(e)) if format!("{e:#}").contains("did not end within") => {
            Err(e.context(after_turn_failed(name, bound)))
        }
        Ok(Err(e)) => Err(e),
        Err(_) => Err(anyhow!("{}", after_turn_failed(name, bound))),
    }
}

/// What an `--after-turn` move that ended without the turn says: the chat, the step, the bound.
fn after_turn_failed(name: &str, bound: std::time::Duration) -> String {
    format!(
        "{name}: step `wait for the running turn` gave up: its turn did not end within {}s \
         (--timeout); nothing moved. Try again later, raise --timeout, or pass --interrupt",
        bound.as_secs()
    )
}

/// How long a move waits, after its commit, for this machine to list the chat reachable on the
/// target (`await_arrival`), and how often it asks. The row is there within a poll or two of
/// the commit while the link is up; the bound is for a link on its way back (connecting,
/// reconnecting, degraded). A link that is offline (never reached and its attempts failed,
/// removed, or its token refused) or idle (no link open, and the wait's own reads are lists,
/// which never dial one, `peer_demand_wait.rs`) ends the wait at once (`link_gone`): no row
/// comes from it within the bound, and waiting it out cost every such move the whole 5 s.
const ARRIVAL_WAIT: std::time::Duration = std::time::Duration::from_secs(5);
const ARRIVAL_POLL: std::time::Duration = std::time::Duration::from_millis(50);

/// The key this machine lists the moved chat `there` under once it runs on `target`
/// (`Hub::rows_by_key`): `TARGET/ID`, the peer's mirrored row, or the bare id when the target
/// is this machine (`--from` a peer to here). Never the bare id for a peer: a move keeps the
/// chat's id, so that names the closed row the source keeps, which no wait turns into a peer's.
fn arrival_key(target: &Target, there: &str) -> String {
    if target.ssh.is_empty() { there.to_owned() } else { format!("{}/{there}", target.name) }
}

/// Whether `reply` (`_acpmux/info` with `sessionIds`, `row: true`) lists the moved chat `id` as
/// a reachable row of a peer: a peer's row, not a last-known copy (`stale`), its link up
/// (`peerState` connected or degraded, as `ls` reads it, `cli/ls_table.rs`). `Err`: why not yet.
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

/// Why the peer `name` in a `_acpmux/peers` answer will not list a moved chat within the
/// arrival bound: its link is offline (never reached and its attempts failed, or removed), idle
/// (nothing opened it; this wait only lists, and a list never dials), or a person must act (its
/// token refused, the peer too old). None while it is up or on its way.
fn link_gone(peers: &Value, name: &str) -> Option<String> {
    let peer = peers
        .get("peers")
        .and_then(Value::as_array)?
        .iter()
        .find(|p| p.get("name").and_then(Value::as_str) == Some(name))?;
    let link = peer.get("link").or_else(|| peer.get("state")).and_then(Value::as_str)?;
    if !matches!(link, "offline" | "idle" | "authFailed" | "updateRequired") {
        return None;
    }
    Some(match peer.get("error").and_then(Value::as_str) {
        Some(error) => format!("peer {link}: {error}"),
        None => format!("peer {link}"),
    })
}

/// Waits, at most `bound`, asking every `poll` (one request for all still waited on), until
/// `observer` lists every moved chat in `there` as reachable on its new machine (`arrived`): a move
/// that ends before then leaves `ls` showing it unknown, its peer reconnecting, though it runs
/// there. One wait for all the chats of a move, not one per chat. Returns the ids not listed by
/// the bound, each with why.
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
        // A chat whose peer link is offline is not coming within the bound: name it now.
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

/// After the moves: done only once this machine lists each moved chat where it went,
/// reachable, else `ls` right after shows it unknown, its peer reconnecting (item D). One wait
/// for them all; a chat still not listed at the bound is named, and still moved.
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
            tell!(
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
    /// `--after-turn`: a running turn ends on its own first; the chat moves at its end.
    pub after_turn: bool,
    /// `--timeout`: with `after_turn`, the longest the move waits for the running turn.
    pub turn_timeout: std::time::Duration,
    pub leave_dirty: bool,
    /// `--carry-changes`: the checkout's uncommitted work goes with the chat
    /// (`session_move_carry.rs`).
    pub carry_changes: bool,
    pub cwd: Option<String>,
    pub dry_run: bool,
    /// `session resume`'s move: once moved, the held queue runs on the target, asked over the
    /// move's own connection (the route `HOST/ID` through this daemon may not know it yet).
    pub resume_there: bool,
    /// `--slow-ok`: copy however long the link takes (the chat keeps running meanwhile); without
    /// it a host whose copy is estimated past [`SLOW_COPY`] is passed over or refused.
    pub slow_ok: bool,
    /// `--from MACHINE`: the chats live on that machine (one of this machine's ssh peers), and
    /// this machine drives their move over ssh to it and to the target. Neither of the two needs
    /// to reach the other: a Mac mini and a cloud VM that only this laptop reaches still trade
    /// chats, and `--machine local` brings one back here.
    pub from: Option<String>,
    /// `--from-snapshot`: the chats start on the target from this machine's copy of them
    /// (`session_move_snapshot.rs`), for a machine that does not answer.
    pub from_snapshot: bool,
    /// `--as HARNESS`: the chats land on the target's harness HARNESS, one for the same agent.
    pub as_harness: Option<String>,
    /// `--send-env NAME`: offered to a target lacking it (`session_move_secret_offer.rs`).
    pub send_env: Vec<String>,
}

impl MoveArgs {
    /// An SSH checkout move carries work by default. A named existing folder is used as-is;
    /// --leave-dirty explicitly leaves uncommitted work on the source.
    fn carries_changes(&self) -> bool {
        self.carry_changes || (!self.leave_dirty && self.cwd.is_none())
    }
}

/// Where the chats being moved live: this machine, or (`--from`) a peer this machine reaches
/// over ssh, whose daemon the move drives through a forward.
#[derive(Clone, Debug)]
pub(crate) enum Source {
    Here,
    /// `socket`: its daemon's socket there, as a move reaches it again (`move_end.rs`).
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

/// The target name that means this machine: `local`, or its own machine name. Only a move
/// `--from` another machine takes it.
pub(crate) fn names_here(host: &str, here: &str) -> bool {
    host.eq_ignore_ascii_case("local") || host.eq_ignore_ascii_case(here)
}

/// One chat's outcome, as printed and in `--json`.
pub(super) async fn run(mut args: MoveArgs, json_out: bool) -> Result<()> {
    peer::validate_env()?;
    if args.from_snapshot {
        return snapshot::run(args, json_out).await;
    }
    let mut local = connect(true).await?;
    // A move from this machine whose client went away is ended first (`move_end.rs`).
    super::move_end::reclaim_dead_moves(&super::move_end::journal_dir()).await;
    let peers = local.request("_acpmux/peers", json!({})).await?;
    let here = crate::pairing::machine_name();
    // `--from MACHINE` of a machine reached only through the team hub: its chats move as
    // `MACHINE/ID` does, asked of its holder (`hub::ask_holder`), resolved once (`hub::holder`).
    let mut resolved = None;
    if let Some(from) = args.from.clone()
        && !args.all_idle
        && !names_here(&from, &here)
        && peer_ssh(&peers, &from).is_none()
        && let Ok(machine) = hub::resolve(&local, &from).await
    {
        resolved = Some(from_hub_machine(&mut args, from, machine));
    }
    // `--from`: the chats' daemon is the peer's, reached through a forward of its local socket.
    let (mut src, source, home, _src_forward) = match &args.from {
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
    let ids = if args.all_idle { idle_chats(&src).await? } else { target_ask::own(&args.sessions) };
    if ids.is_empty() {
        bail!("no chat to move: name one or more, run inside a chat, or pass --all-idle");
    }
    let mut holders = Vec::with_capacity(ids.len());
    for key in &ids {
        holders.push(if matches!(source, Source::Here) && !args.all_idle {
            hub::holder(&local, key, &here, &peers, resolved.as_ref()).await?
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
        // The hub's own reason goes in the message: "not listed" and "not read yet" need
        // different next steps, and `{}` of a context shows only the outer line.
        Some(hub::resolve(&src, &args.host).await.map_err(|e| hub::unlisted(&args.host, &e))?)
    } else {
        None
    };
    let mut targets = if drive_here && hub_target.is_none() {
        let here_target = match &source {
            Source::Peer { .. } if names_here(&args.host, &here) => Some(Target {
                name: here.clone(),
                ssh: String::new(),
                vm_boundary: false,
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
            // Always this machine's daemon (`hub_target` needs `Source::Here`): a restart of
            // it is dialed again, and the chats after it move on the next one.
            let redial = crate::output::reconnect_after_update;
            let row = hub::one_across_restart(&mut src, key, &args, &home, target, redial).await;
            local = src.clone();
            row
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
                tell!("{line}");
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
                       "preflight": o.preflight, "interrupts": o.interrupts, "envLacking": o.env_lacking, "targetSessionId": o.there, "reachable": o.reachable,
                       "stagesMs": o.stages.json(), "frozenMs": o.stages.frozen_ms(), "receipt": o.receipt})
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

/// The error a move ends with when any chat did not move: each such chat and why, in its message
/// (text output) and as `data.failed` (`--json`'s error envelope), so a caller that reads only the
/// last line still learns the reason. A move once ended with only "1 of 1 chats did not move".
fn not_moved(outcomes: &[Outcome]) -> Option<crate::errors::AppError> {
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
                   "reason": o.error, "errorCode": o.error_code, "moved": o.moved,
                   "source_retained": o.source_retained})
        })
        .collect();
    let incomplete = failed.iter().any(|o| o.moved);
    let message = format!(
        "{} of {} chats {}: {}",
        failed.len(),
        outcomes.len(),
        if incomplete { "have incomplete moves" } else { "did not move" },
        reasons.join("; ")
    );
    let code = crate::errors::Code::Runtime;
    Some(
        crate::errors::AppError::new(
            code,
            if incomplete { "move_incomplete" } else { "not_moved" },
            message,
        )
        .with_data(json!({"failed": rows})),
    )
}

fn print_outcome(o: &Outcome, dry_run: bool) {
    let host = o.host.as_deref().unwrap_or("?");
    let cwd = o.cwd.as_deref().unwrap_or("?");
    match &o.error {
        Some(e) if o.moved => {
            tell!("{} ({}): moved to {host} in {cwd}; {e}", o.name, o.session)
        }
        Some(e) => tell!("{} ({}): not moved: {e}", o.name, o.session),
        None => {
            let name = quiet::shown(&o.name);
            if dry_run {
                println!("{name} ({}): would move to {host} in {cwd}", o.session);
            } else {
                println!("{name} ({}): moved to {host} in {cwd}{}", o.session, carried_text(o));
            }
        }
    }
}

/// `, with N uncommitted files (left here: .env)` for a move that carried changes.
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

/// `session move --abort CHAT...`: ends each named chat's stale move now, the way its watch
/// would after the lease (`_acpmux/transfer_end_stale`, `hub/transfer_live.rs`).
pub(super) async fn end_stale(
    sessions: &[String],
    from: Option<&str>,
    take_back: bool,
    json_out: bool,
) -> Result<()> {
    peer::validate_env()?;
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
                    tell!("{key}: not ended: {e:#}");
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

/// Where `session resume` moved a stopped chat (`move_off_interactive`): the peer, the chat's
/// id there routed through it (`HOST/ID`), and whether a held queue ran there (`Err`: why not;
/// the chat moved all the same).
pub(crate) struct MovedOff {
    pub host: String,
    pub routed: String,
    pub resumed: Result<bool, String>,
}

/// `session resume`'s move of the stopped chat `id` off this machine, one a person works at: the
/// same steps and pick as `session move ID --host auto`. `Err`: it did not move, and why (no peer
/// has room, a refusal, a failed step given back); the chat is here as it was.
pub(crate) async fn move_off_interactive(src: &Client, id: &str) -> Result<MovedOff> {
    move_auto(src, id, true).await
}

/// The idle chat `id` moved off this machine as `session move ID --host auto` moves it, with no
/// one asking: the daemon's automatic evacuation (`hub/auto_evacuate.rs`) calls this with
/// `resume_there` false. `Err`: it did not move, and why; the chat is here as it was.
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

/// Every chat here that is open and between turns: not closed, not running, not being moved.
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
    let started = std::time::Instant::now();
    let started_at = chrono::Utc::now().to_rfc3339();
    let mut o = Outcome::new(key);
    if let Err(e) = move_steps(src, source, key, args, home, targets, &mut o).await {
        o.error = Some(format!("{e:#}"));
    }
    if !args.dry_run {
        let row = receipt::record(&o, source, started, &started_at);
        if let Err(e) = receipt::append(&row) {
            tell!("move: could not save move receipt: {e:#}");
        }
        tracing::info!(receipt = %row, "session move receipt");
        o.receipt = Some(row);
    }
    o
}

/// The checkout `cwd` is in, unless `--cwd` names the folder there (no checkout is carried).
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
        // Another machine's checkout goes as a bundle into a repository made here, whatever its
        // origin (`session_move_private.rs`).
        Some(ssh) => checkout_on(&ssh, &cwd).map(|c| c.map(|c| Checkout { origin: None, ..c })),
    })
    .await?
}

/// The fixed script that reads the checkout a folder is in on a source machine (`--from`): the
/// folder on stdin; `none`, or tab-separated `top`, `branch`, `origin` and `default` (origin's
/// HEAD, `origin/main`) lines and a `dirty`
/// line when it has uncommitted changes. Exit 3: git status failed. A repository with no origin
/// and no commit answers `none`, as [`checkout_of`] reads it.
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
        && crate::hosts::plain_path(&text)
        && !text.split('/').any(|c| c == ".."))
    {
        bail!("the source's checkout folder is not a plain path");
    }
    Ok(Some(Checkout { top, branch, origin, dirty, default_branch }))
}

/// The branch `git symbolic-ref --short refs/remotes/origin/HEAD` names (`origin/main` → `main`).
fn origin_head(short: &str) -> Option<String> {
    short.trim().strip_prefix("origin/").filter(|b| !b.is_empty()).map(str::to_owned)
}

/// Where a move's snapshot of a shared branch goes on origin: outside `refs/heads`, so no branch
/// moves and no branch list shows it.
const SNAPSHOT_REFS: &str = "refs/acpmux/moves/";

/// A fresh ref of [`SNAPSHOT_REFS`] for one move.
fn snapshot_ref() -> String {
    format!("{SNAPSHOT_REFS}{}", uuid::Uuid::now_v7().simple())
}

/// The git checkout `cwd` is in on the ssh host `ssh`, if any.
fn checkout_on(ssh: &str, cwd: &Path) -> Result<Option<Checkout>> {
    let input = format!("{}\n", cwd.display());
    let out = crate::hosts::Remote::exec(
        &crate::hosts::SshRemote(ssh),
        CHECKOUT_SCRIPT,
        Some(input.as_bytes()),
    )?;
    if !out.ok {
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("reading the checkout of {} on {ssh} failed: {last}", cwd.display());
    }
    parse_checkout(&out.stdout)
}

/// The move's git writes for the chat name its lane ([`lane_of`]); lane-gh's service identity is
/// not the lane's, so it is dropped (as `lane_move_rescue.py` does for its push).
fn named(command: &mut StdCommand, lane: Option<&str>) {
    if let Some(lane) = lane {
        command.env("LANE_GH_LANE", lane).env_remove("LANE_GH_SERVICE");
    }
}

/// The stdin of [`PUSH_SCRIPT`] and [`DROP_REF_SCRIPT`]: the checkout, the ref, the lane.
fn script_input(top: &Path, dest: &str, lane: Option<&str>) -> String {
    format!("{}\n{dest}\n{}\n", top.display(), lane.unwrap_or_default())
}

/// The fixed script that pushes HEAD on a source machine, never forced: the checkout, the
/// full ref it goes to (`refs/heads/BRANCH`, or a [`SNAPSHOT_REFS`] one) and the chat's lane
/// ([`lane_of`], may be empty or absent) on stdin; prints the commit pushed.
/// Its third line names the lane (see [`named`]); a lane of any other characters is refused.
pub(crate) const PUSH_SCRIPT: &str = r#"read -r top; read -r dest; read -r lane || lane=""
case "$lane" in "") ;; *[!A-Za-z0-9._-]*) exit 2;; *) LANE_GH_LANE=$lane; export LANE_GH_LANE; unset LANE_GH_SERVICE;; esac
case "$dest" in refs/heads/*|refs/acpmux/moves/*) ;; *) exit 2;; esac
head=$(git -C "$top" rev-parse HEAD) || exit 2
git -C "$top" push --quiet origin "HEAD:$dest" || exit 3
printf '%s\n' "$head""#;

/// The fixed script that deletes a move's own [`SNAPSHOT_REFS`] ref on origin, best effort; its
/// stdin as [`PUSH_SCRIPT`]'s.
const DROP_REF_SCRIPT: &str = r#"read -r top; read -r dest; read -r lane || lane=""
case "$lane" in "") ;; *[!A-Za-z0-9._-]*) exit 2;; *) LANE_GH_LANE=$lane; export LANE_GH_LANE; unset LANE_GH_SERVICE;; esac
case "$dest" in refs/acpmux/moves/*) ;; *) exit 2;; esac
git -C "$top" push --quiet origin ":$dest""#;

/// Deletes the snapshot ref `dest` from origin, from the checkout `top` here, as `lane`; best
/// effort.
fn drop_ref(top: &Path, dest: &str, lane: Option<&str>) {
    let input = script_input(top, dest, lane);
    let _ = run_here(DROP_REF_SCRIPT, input.as_bytes());
}

/// [`drop_ref`] on the ssh host `ssh`.
fn drop_ref_on(ssh: &str, top: &Path, dest: &str, lane: Option<&str>) {
    let input = script_input(top, dest, lane);
    let _ = crate::hosts::Remote::exec(
        &crate::hosts::SshRemote(ssh),
        DROP_REF_SCRIPT,
        Some(input.as_bytes()),
    );
}

/// [`push_branch`] on the ssh host `ssh`.
fn push_branch_on(ssh: &str, top: &Path, dest: &str, lane: Option<&str>) -> Result<String> {
    let branch = dest.strip_prefix("refs/heads/").unwrap_or(dest);
    let input = script_input(top, dest, lane);
    let out = crate::hosts::Remote::exec(
        &crate::hosts::SshRemote(ssh),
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

/// Applies `carry` in the chat's new folder `there` on the ssh host `host` (this machine when
/// empty), through [`carry::APPLY_SCRIPT`].
/// `theirs`: another machine made them, so they are measured first and git runs [`quiet::alone`].
fn apply_carry(host: &str, there: &str, carry: &Carry, theirs: bool) -> Result<()> {
    let input = carry::apply_input(there, carry)?;
    let script = carry::APPLY_SCRIPT;
    let out = if theirs {
        for made in [&carry.staged_patch, &carry.patch] {
            patch::check(made, pack::MAX_UNPACKED)?;
        }
        watch::run(&quiet::alone(patch::APPLY), &input, Path::new(there))?
    } else if host.is_empty() {
        run_here(script, &input)?
    } else {
        crate::hosts::Remote::exec(&crate::hosts::SshRemote(host), script, Some(&input))?
    };
    if !out.ok {
        let host = if host.is_empty() { "this machine" } else { host };
        let last = out.stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        bail!("its uncommitted changes did not apply in {there} on {host}: {last}");
    }
    Ok(())
}

/// The fixed script that bundles a checkout with no `origin` on the machine it is on: its top
/// folder on stdin; prints its HEAD, then a `git bundle` of every branch and tag in base64. The
/// checkout's refs, index and working tree never change.
pub(crate) const BUNDLE_SCRIPT: &str = r#"read -r top || exit 2
cd -- "$top" || exit 2
git rev-parse --verify -q HEAD || { echo "it has no commit to carry" >&2; exit 3; }
s=$(mktemp -d) || exit 2
trap 'rm -rf -- "$s"' EXIT
git bundle create "$s/b" HEAD --branches --tags 2>"$s/err" || { cat -- "$s/err" >&2; exit 3; }
base64 <"$s/b" | tr -d '\n'
echo"#;

/// The fixed script that makes a bundled checkout on the target: its top folder, branch, the
/// commit it is at and the chat's subfolder on four lines of stdin, then the bundle's bytes. A
/// fresh repository of its own, no remote: into the folder when it is missing or empty, else a
/// new one beside it (never into anything already there). Prints the chat's folder.
pub(crate) const UNBUNDLE_SCRIPT: &str = r#"read -r d || exit 2; read -r branch || exit 2; read -r at || exit 2; read -r sub
case "$d" in /*) ;; *) exit 2;; esac
case "$branch" in -*) exit 2;; esac
if [ -e "$d" ] && [ -n "$(ls -A -- "$d" 2>/dev/null)" ]; then
  d=$(mktemp -d "$d.moved.XXXXXX") || exit 1
else
  mkdir -p -- "$d" || exit 1
fi
b=$(mktemp) || exit 1
trap 'rm -f -- "$b"' EXIT
cat >"$b" || exit 1
git init -q -- "$d" >/dev/null || exit 1
# Another machine's: git writes each file as it keeps it (`session_move_quiet.rs`).
if [ -n "$limit" ]; then acpmux_as_kept "$d" || exit 1; fi
git -C "$d" fetch -q --update-head-ok "$b" '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' || exit 1
if [ -z "$branch" ]; then git -C "$d" fetch -q "$b" HEAD || exit 1; fi
# Another machine's: what its checkout would write, counted before any of it is written. A tree
# can name itself many times over, so the count stops at the limit. Its folders count too: a tree
# with no file at all can still have no end.
if [ -n "$limit" ]; then
  git -C "$d" ls-tree -r -t -l "${branch:+refs/heads/}${branch:-$at}" | awk -v max="$limit" -v most="$most" '
    { files++; if ($4 != "-") size += $4; if (size > max || files > most) { bad = 1; exit } } END { exit bad }' \
    || { echo "its checkout is more than $((limit >> 30)) GiB or $most files" >&2; exit 6; }
fi
if [ -n "$branch" ]; then git -C "$d" symbolic-ref HEAD "refs/heads/$branch" && git -C "$d" reset -q --hard || exit 1
else git -C "$d" -c advice.detachedHead=false checkout -q --detach "$at" || exit 1; fi
head=$(git -C "$d" rev-parse HEAD) || exit 1
if [ "$head" != "$at" ]; then echo "the new repository is at $head, not $at" >&2; exit 4; fi
# The subfolder may go through a link in the bundle: look where the part that is there leads,
# before anything is made.
top=$(cd -- "$d" && pwd -P) || exit 1
if [ -n "$limit" ]; then
  # Another machine's link is not even asked where it leads.
  rest=$sub p=$d
  while [ -n "$rest" ]; do
    p=$p/${rest%%/*}
    case "$rest" in */*) rest=${rest#*/};; *) rest=;; esac
    if [ -L "$p" ] || [ "${p##*/}" = .. ]; then echo "the chat's subfolder leaves its new folder: pass --cwd" >&2; exit 5; fi
  done
fi
p=$d/$sub
while [ ! -e "$p" ] && [ ! -L "$p" ]; do p=$(dirname -- "$p"); done
at=$(cd -- "$p" 2>/dev/null && pwd -P)
case "/$sub/" in */../*) at=;; esac
case "$at/" in "$top"/*) ;; *) echo "the chat's subfolder leaves its new folder: pass --cwd" >&2; exit 5;; esac
if [ -n "$sub" ]; then mkdir -p -- "$d/$sub" || exit 1; fi
cd -- "$d/$sub" && pwd -P"#;

/// [`BUNDLE_SCRIPT`] on the source (this machine, or the ssh host `ssh`): the checkout's HEAD
/// and the bundle's bytes.
fn read_bundle(ssh: Option<&str>, top: &Path) -> Result<(String, Vec<u8>)> {
    let input = format!("{}\n", top.display());
    let out = match ssh {
        None => run_here(BUNDLE_SCRIPT, input.as_bytes())?,
        Some(ssh) => crate::hosts::Remote::exec(
            &crate::hosts::SshRemote(ssh),
            BUNDLE_SCRIPT,
            Some(input.as_bytes()),
        )?,
    };
    parse_bundle(&out).with_context(|| format!("bundling {} (it has no origin)", top.display()))
}

/// [`BUNDLE_SCRIPT`]'s answer: HEAD, then the bundle in base64.
fn parse_bundle(out: &crate::hosts::RemoteOut) -> Result<(String, Vec<u8>)> {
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

/// Makes the bundled checkout `top` on `branch` at `commit` on the ssh host `host` (this machine
/// when empty) through [`UNBUNDLE_SCRIPT`]; returns the chat's folder there (`subdir` inside).
/// `theirs`: another machine made the bundle, so its checkout is measured first and git runs
/// [`quiet::alone`].
fn unbundle_folder(
    host: &str,
    top: &str,
    branch: &str,
    subdir: &str,
    commit: &str,
    bundle: &[u8],
    theirs: bool,
) -> Result<String> {
    let mut input = format!("{top}\n{branch}\n{commit}\n{subdir}\n").into_bytes();
    input.extend_from_slice(bundle);
    let limit = if theirs { pack::MAX_UNPACKED.to_string() } else { String::new() };
    let mut script = format!("limit={limit} most={}\n{UNBUNDLE_SCRIPT}", pack::MAX_ENTRIES);
    if theirs {
        script = quiet::alone(&script);
    }
    let script = &script;
    let out = if theirs {
        watch::run(script, &input, Path::new(top))?
    } else if host.is_empty() {
        run_here(script, &input)?
    } else {
        progress::begin("the checkout's bundle", input.len() as u64);
        let out = crate::hosts::Remote::exec(&crate::hosts::SshRemote(host), script, Some(&input));
        progress::end();
        out?
    };
    let host = if host.is_empty() { "this machine" } else { host };
    if !out.ok {
        return Err(folder_failure(host, &out));
    }
    let path = out.stdout.lines().last().unwrap_or_default().trim().to_owned();
    if !(path.starts_with('/') && crate::hosts::plain_path(&path)) {
        bail!("{host} answered no plain folder path for the chat");
    }
    Ok(path)
}

/// This machine's daemon as a target (`--machine local`): its home and local socket.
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
    // No origin and no commit (a home folder `git init`ed and never committed, as every lane VM's
    // is): nothing to push or bundle, so it moves as the plain folder it is. Bundling it refused
    // "it has no commit to carry", which kept a held VM's home-folder chats from ever draining.
    if origin.is_none() && git(&top, &["rev-parse", "--verify", "-q", "HEAD"]).is_none() {
        return Ok(None);
    }
    let status = git(&top, &["status", "--porcelain", "--untracked-files=normal"])
        .ok_or_else(|| anyhow!("git status failed in {}", top.display()))?;
    let default_branch = git(&top, &["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"])
        .and_then(|h| origin_head(&h));
    Ok(Some(Checkout { top, branch, origin, dirty: !status.is_empty(), default_branch }))
}

/// `before` (a [`checkout_of`] answer) with its branch and its uncommitted changes read again,
/// the two that can change while a chat runs: two git calls in place of [`checkout_of`]'s six.
fn checkout_refreshed(before: Checkout) -> Result<Checkout> {
    let top = &before.top;
    let branch = git(top, &["symbolic-ref", "-q", "--short", "HEAD"]).filter(|b| !b.is_empty());
    let status = git(top, &["status", "--porcelain", "--untracked-files=normal"])
        .ok_or_else(|| anyhow!("git status failed in {}", top.display()))?;
    Ok(Checkout { branch, dirty: !status.is_empty(), ..before })
}

/// Pushes HEAD of `top` to the full ref `dest` on `origin` (`refs/heads/BRANCH`, or a
/// [`SNAPSHOT_REFS`] one), never forced: a branch that moved on there refuses the move rather
/// than losing either side. The push names the chat's lane `lane` ([`named`]). Returns the
/// commit pushed.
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

/// What the target says about itself: its home, its daemon's local socket, the disk free
/// under its home, and the harness ids it has profiles for (`None`: it did not say).
#[derive(Clone, Debug)]
struct RemoteDaemon {
    home: String,
    socket: String,
    disk_free: Option<u64>,
    harnesses: Option<Vec<String>>,
    /// Bytes a second a fresh ssh carries there, and the move's copy estimated at it
    /// (`session_move_link.rs`); `None`: not probed (a small chat, or the probe failed).
    rate: Option<f64>,
    copy_secs: Option<f64>,
}

impl RemoteDaemon {
    /// Why this target cannot run a chat of `harness`: it listed its harnesses and neither that
    /// one nor one named for its agent (`claude-router` -> `claude`) is among them; the chat lands on
    /// the target's profile for the same agent (`hub/transfer_in.rs` `received_harness`). A
    /// target that listed none (an older build, no answer) is not refused here; its
    /// `transfer_receive` still is.
    fn lacks(&self, harness: &str) -> Option<String> {
        let listed = self.harnesses.as_ref()?;
        let agent = crate::config::name_agent(harness);
        let runs = |h: &String| h == harness || crate::config::name_agent(h) == agent;
        (!harness.is_empty() && !listed.iter().any(runs)).then(|| {
            format!("agent {harness:?} is not configured there (`acpmux harness list` there)")
        })
    }
}

/// Discovery uses `peer::about_script`: defaults to acpmux on PATH, with optional
/// explicit per-SSH-destination binary/state selection via ACPMUX_MOVE_PEERS.
/// The discovery script's answer, checked: plain absolute paths only, since both reach ssh's argv.
fn parse_about(stdout: &str) -> Result<RemoteDaemon> {
    let mut lines = stdout.lines();
    let home = lines.next().unwrap_or_default().trim().to_owned();
    let status: Value =
        serde_json::from_str(lines.next().unwrap_or_default()).unwrap_or(Value::Null);
    // The daemon says where it listens: a socket path is never guessed (per-build state roots).
    let socket = status.get("socket").and_then(Value::as_str).unwrap_or_default().to_owned();
    let plain = |p: &str| p.starts_with('/') && crate::hosts::plain_path(p);
    if !plain(&home) {
        bail!("the target's home is not a plain absolute path");
    }
    if !plain(&socket) {
        bail!("the target daemon's socket is not a plain absolute path (is acpmux running there?)");
    }
    let disk_free =
        lines.next().and_then(|l| l.trim().parse::<u64>().ok()).map(|kib| kib.saturating_mul(1024));
    // `df` prints one line or none, so the harness list is the first JSON line after it.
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

/// The fixed script that makes a chat's folder on the target and prints its real path. Its
/// values come on stdin, one per line, never in the script.
const PLAIN_SCRIPT: &str = r#"read -r d || exit 2; mkdir -p -- "$d" && cd -- "$d" && pwd -P"#;
/// What the folder scripts write on stderr for the person to read: shown even when they succeed.
pub(crate) const FOLDER_NOTE: &str = "acpmux move: ";
/// With a `ref` and `at` line (a snapshot of a shared branch), a detached checkout of the commit
/// `at`, fetched from origin's `ref`; never a checkout of the branch itself.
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
elif command -v wt >/dev/null 2>&1 && [ "${theirs:-}" != old ]; then
  out=$(wt new "$repo" "$branch") || exit 1
  dir=$(printf '%s\n' "$out" | tail -n 1)
else
  # A fresh clone of its own, never one another chat or lane may be writing in.
  base="$HOME/Projects/checkouts/$(printf '%s' "$repo" | tr / -)"
  mkdir -p -- "$base" || exit 1
  dir=$(mktemp -d "$base/$(printf '%s' "$branch" | tr / -).XXXXXX") || exit 1
  git clone -q ${theirs:+--no-checkout} --branch "$branch" -- "$url" "$dir" || exit 1
fi
if [ -n "${theirs:-}" ]; then
  their_files || exit 1
# Its submodules, as the chat had them: a fresh worktree or clone leaves them empty.
elif [ -f "$dir/.gitmodules" ]; then
  git -C "$dir" submodule update --init --recursive -q >/dev/null 2>&1 \
    || echo "acpmux move: its submodules were not checked out: run git submodule update --init there" >&2
fi
# A sparse checkout may leave the chat's subfolder out: check it out too.
if [ -n "$sub" ] && [ ! -d "$dir/$sub" ]; then
  git -C "$dir" sparse-checkout add -- "$sub" >/dev/null 2>&1 || true
fi
top=$(cd -- "$dir" && pwd -P) && at=$(cd -- "$dir/$sub" && pwd -P) || exit 1
# The checkout's own link may lead the subfolder anywhere on this machine.
case "$at/" in "$top"/*) printf '%s\n' "$at";; *) echo "the chat's subfolder leaves its new folder: pass --cwd" >&2; exit 5;; esac"#;

/// A folder `script` for a branch that another machine named (a hub move). It starts no program
/// that the person's settings name by a path in the checkout (`quiet::from_origin`: filters too),
/// and asks no server that the branch's own files name ([`THEIRS`]).
fn from_hub(script: &str) -> String {
    quiet::from_origin(&format!("{THEIRS}{script}"))
}

/// `theirs` is `old` when this machine's git (before 2.31) takes no settings from the
/// environment: `wt`, which starts a git of its own, is not used then.
///
/// `their_files` writes the files of a checkout that has none (a clone), or that has its Git LFS
/// files as pointers (`wt`). Only git writes: git-lfs before 3.7.1 follows links when it writes by
/// itself (`git lfs pull`, CVE-2025-26625). git-lfs reads its server from `.lfsconfig`, so the
/// commit is asked for one before the first file is there. A Mac's disk also takes letters that
/// are not ASCII for that name, so a name with such letters and no others than its own counts.
const THEIRS: &str = r#"theirs=1
set -- core.hooksPath=/dev/null core.fsmonitor=false submodule.recurse=false fetch.recurseSubmodules=false
git() {
  command git -c core.hooksPath=/dev/null -c core.fsmonitor=false \
    -c submodule.recurse=false -c fetch.recurseSubmodules=false "$@"
}
n=${GIT_CONFIG_COUNT:-0}
for setting in "$@"; do
  export "GIT_CONFIG_KEY_$n=${setting%%=*}" "GIT_CONFIG_VALUE_$n=${setting#*=}"
  n=$((n + 1)); export GIT_CONFIG_COUNT=$n
done
[ "$(command git config core.hooksPath)" = /dev/null ] || theirs=old
pointers=${GIT_LFS_SKIP_SMUDGE:-}
export GIT_LFS_SKIP_SMUDGE=1
their_files() {
  if [ -n "$(git -C "$dir" ls-tree HEAD -- .gitmodules)" ]; then
    echo "acpmux move: its submodules were not fetched: run git submodule update --init there, if you know them" >&2
  fi
  if git -C "$dir" config --get-regexp '^filter[.]lfs[.](smudge|process)$' >/dev/null && [ "$pointers" != 1 ]; then
    if git -C "$dir" -c core.quotePath=true ls-tree --name-only HEAD | sed 's/\\[0-7][0-7][0-7]//g' \
      | LC_ALL=C grep -qixE '[.]lfsconfig|"[lfsconig]*[.][.lfsconig]*"'; then
      echo "acpmux move: its Git LFS files stay pointers, since its .lfsconfig names a server. If you know it, run git lfs pull there, with git-lfs 3.7.1 or later" >&2
    elif [ -z "$(git -C "$dir" ls-files | head -n 1)" ] \
      || [ -n "$(git -C "$dir" ls-files -- ':(attr:filter=lfs)' | head -n 1)" ]; then
      # git writes a file again only when it does not know it.
      unset GIT_LFS_SKIP_SMUDGE
      git -C "$dir" read-tree --empty && git -C "$dir" reset -q --hard && return
      export GIT_LFS_SKIP_SMUDGE=1
      echo "acpmux move: its Git LFS files stay pointers, since they could not be fetched: run git lfs pull there, with git-lfs 3.7.1 or later" >&2
      git -C "$dir" read-tree --empty
    fi
  fi
  [ -n "$(git -C "$dir" ls-files | head -n 1)" ] || git -C "$dir" reset -q --hard
}
"#;

/// Makes `folder` on the ssh host `host` (this machine when empty) and returns its path there.
/// `at`: a snapshot's ref and commit, checked out detached instead of the branch.
fn prepare_folder(host: &str, folder: &Folder, at: Option<(&str, &str)>) -> Result<String> {
    prepare_folder_with(host, folder, at, str::to_owned)
}

/// [`prepare_folder`], its script as `guard` gives it.
fn prepare_folder_with(
    host: &str,
    folder: &Folder,
    at: Option<(&str, &str)>,
    guard: fn(&str) -> String,
) -> Result<String> {
    let (script, input) = match folder {
        Folder::Plain { cwd } => (PLAIN_SCRIPT, format!("{cwd}\n")),
        Folder::Worktree { repo, url, branch, subdir, .. } => {
            let pin = at.map_or_else(String::new, |(r, c)| format!("{r}\n{c}\n"));
            (WORKTREE_SCRIPT, format!("{repo}\n{branch}\n{url}\n{subdir}\n{pin}"))
        }
        // Its bundle comes with it: `unbundle_folder` makes it.
        Folder::Bundle { top, .. } => bail!("{top} is made from its bundle, which was not read"),
    };
    let script = &guard(script);
    let out = if host.is_empty() {
        run_here(script, input.as_bytes())?
    } else {
        crate::hosts::Remote::exec(&crate::hosts::SshRemote(host), script, Some(input.as_bytes()))?
    };
    let host = if host.is_empty() { "this machine" } else { host };
    if !out.ok {
        return Err(folder_failure(host, &out));
    }
    for note in out.stderr.lines().filter_map(|l| l.strip_prefix(FOLDER_NOTE)) {
        tell!("move: {host}: {}", note.trim());
    }
    let path = out.stdout.lines().last().unwrap_or_default().trim().to_owned();
    if !(path.starts_with('/') && crate::hosts::plain_path(&path)) {
        bail!("{host} answered no plain folder path for the chat");
    }
    Ok(path)
}

/// Makes `folder` on this machine (the target of a hub move, `hub/transfer_pull.rs`) as a move
/// over ssh makes it there, and returns its path. Another machine named its branch.
pub(crate) fn prepare_folder_here(folder: &Folder) -> Result<String> {
    prepare_folder_here_as(folder, from_hub)
}

fn prepare_folder_here_as(folder: &Folder, guard: fn(&str) -> String) -> Result<String> {
    let there = prepare_folder_with("", folder, None, guard)?;
    if matches!(folder, Folder::Worktree { .. }) {
        look::still_there("", &there)?;
    }
    Ok(there)
}

/// Explain a remote folder command failure without dropping the only useful diagnostic. SSH
/// wrappers occasionally leave stderr empty while the script writes its reason to stdout, and a
/// quiet non-zero exit must still be distinguishable from a successful empty answer.
fn folder_failure(host: &str, out: &crate::hosts::RemoteOut) -> anyhow::Error {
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
fn run_here(script: &str, input: &[u8]) -> Result<crate::hosts::RemoteOut> {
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
    Ok(crate::hosts::RemoteOut {
        ok: out.status.success(),
        stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
    })
}

/// A chosen target: its peer name and ssh destination, and its discovery answer when the
/// pick already asked (`auto` asks each host it tries).
#[derive(Clone, Default)]
struct Target {
    name: String,
    ssh: String,
    vm_boundary: bool,
    probed: Option<RemoteDaemon>,
}

impl Target {
    async fn remote(&self) -> Result<RemoteDaemon> {
        let ssh = self.ssh.clone();
        tokio::task::spawn_blocking(move || about(&ssh)).await?
    }
}

/// Asks the ssh host `ssh` for [`RemoteDaemon`] over a fresh ssh, the way the move reaches it.
fn about(ssh: &str) -> Result<RemoteDaemon> {
    let out =
        crate::hosts::Remote::exec(&crate::hosts::SshRemote(ssh), &peer::about_script(ssh)?, None)?;
    if !out.ok {
        let why = out.stderr.lines().filter(|l| !l.trim().is_empty()).collect::<Vec<_>>();
        bail!("ssh to {ssh} failed: {}", why.join("; ").trim());
    }
    parse_about(&out.stdout)
}

/// Where chats go: the one peer named, or (`auto`) the placement's pick among the peers, one
/// host per checkout, spread by the chats this run placed.
struct Targets {
    named: Option<String>,
    peers: Vec<(String, String, bool)>,
    by_group: HashMap<PathBuf, Target>,
    placed: HashMap<String, f64>,
    /// Hosts `auto` found it could not reach in this run, and why: not asked again.
    unreachable: HashMap<String, String>,
    /// This machine, when it is the named target (`--machine local` with `--from`).
    here: Option<Target>,
    /// Placement must describe the initiating daemon's peers, even when the chat lives elsewhere.
    observer: Option<std::sync::Arc<Client>>,
}

impl Targets {
    fn new(host: &str, peers: &Value) -> Result<Self> {
        Self::with_here(host, peers, None)
    }

    /// [`Targets::new`]; `here` is this machine as the named target (`--machine local` on a move
    /// `--from` another machine).
    fn with_here(host: &str, peers: &Value, here: Option<Target>) -> Result<Self> {
        let peers = steps::parse_peer_targets(peers);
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
            && !peers.iter().any(|(p, _, _)| p.eq_ignore_ascii_case(n))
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

    /// The source cannot also be a destination, including saved aliases for its SSH endpoint.
    fn exclude_source(&mut self, source: &Source, registry: Option<&Value>) -> Result<()> {
        let Source::Peer { name, ssh, .. } = source else { return Ok(()) };
        let identity = crate::placement::move_targets::identity;
        let source_id = identity(registry, name);
        let is_source = |peer: &str, endpoint: &str| {
            identity(registry, peer) == source_id || endpoint.eq_ignore_ascii_case(ssh)
        };
        if let Some(named) = &self.named
            && self.peers.iter().any(|(peer, endpoint, _)| {
                peer.eq_ignore_ascii_case(named) && is_source(peer, endpoint)
            })
        {
            bail!("the chats are on {name} already: name another machine");
        }
        self.peers.retain(|(peer, endpoint, _)| !is_source(peer, endpoint));
        Ok(())
    }

    fn target(&self, name: &str) -> Option<Target> {
        self.peers.iter().find(|(p, _, _)| p.eq_ignore_ascii_case(name)).map(|(p, ssh, vm)| {
            Target { name: p.clone(), ssh: ssh.clone(), vm_boundary: *vm, probed: None }
        })
    }

    /// The target for a chat of `harness` in `group` (its checkout, or its folder), whose move
    /// writes about `need` bytes there.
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
        // Named targets only check registry holds (`placement::held`), skipping `_acpmux/place`.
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
                // A machine a person works at is never a target (`server/place.rs`).
                let observer = self.observer.as_deref().unwrap_or(src);
                let verdict = observer
                    .request(
                        "_acpmux/place",
                        json!({"work":"agent","offInteractive":true,"outdatedOk":true,"harness":harness}),
                    )
                    .await?;
                let hosts =
                    verdict.get("hosts").and_then(Value::as_array).cloned().unwrap_or_default();
                let (order, mut skipped) = ranked(&hosts, &self.placed, |n| {
                    auto_refusal(n, self.target(n).is_some(), registry.as_ref())
                });
                for line in outdated_lines(&hosts, &order) {
                    tell!("{line}");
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
                    tell!("auto: passed over {name}: {why}");
                }
                if let Some(warning) = &walked.warning {
                    tell!("auto: {warning}");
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

/// Why `--machine auto` passes over the placement host `name` (`ssh`: an ssh peer of this
/// daemon), from the registry: not an ssh peer, a machine `placement::auto_move_refusal` names
/// (a person's own, never a dependency; a last-resort host), or one `placement::held` holds or
/// someone reserved. `None`: it may take the move.
fn auto_refusal(name: &str, ssh: bool, registry: Option<&Value>) -> Option<String> {
    if !ssh {
        return Some("not an ssh peer of this daemon".to_owned());
    }
    crate::placement::auto_move_refusal(registry, name)
        .map(|why| format!("{why} with --machine {name}"))
        .or_else(|| crate::placement::held(registry, name))
}

/// One line for each host of `order` placement marks `outdated` (its build differs from this
/// one's; `server/place.rs` `outdatedOk`): it stays ranked, since the move reaches its daemon
/// over ssh, and the line gives the one command that refreshes it. Not run by the move: an
/// update restarts that daemon and every chat live on it.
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

/// `--from FROM` as `FROM/ID` keys, for a source machine reached through the team hub.
fn from_hub_machine(args: &mut MoveArgs, from: String, machine: Value) -> (String, Value) {
    for key in args.sessions.iter_mut().filter(|key| !key.contains('/')) {
        *key = format!("{from}/{key}");
    }
    args.from = None;
    (from, machine)
}

/// What [`walk`] found: the target (with its answer), the hosts it passed over and why, the
/// unreachable ones among them, and a warning when the pick is short of disk.
#[derive(Default)]
struct Walked {
    pick: Option<Target>,
    skipped: Vec<(String, String)>,
    unreachable: Vec<(String, String)>,
    warning: Option<String>,
}

const GB: f64 = 1e9;

/// Tries `order` (best first) until a host answers over a fresh ssh (`probe`) with room on its
/// disk for this move: its free bytes, less `need`, at or over its floor (`floor`, bytes). A
/// host that does not answer is passed over: a peer link the daemon still calls connected says
/// nothing about a new ssh (a pool slot with no VM behind it fails there). One short of disk is
/// passed over too, but when every host that answers is short, the one with the most free takes
/// the move with a warning: disk floors only warn. A host that answers no disk reading is
/// taken. A host that lists its harnesses without `harness` is passed over whatever its disk:
/// it would refuse the chat (2026-11-22: auto picked a lane VM with only the `claude` profile
/// for a chat of another Claude profile, and the move failed there with `transfer.harness`).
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
    // Only slow hosts answer: the fastest, which the move refuses without `--slow-ok`.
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

/// The bytes of `top`'s tracked tree at HEAD: what a fresh checkout of its branch writes.
/// `None` when git cannot say.
fn tree_bytes(top: &Path) -> Option<u64> {
    let out = StdCommand::new("git")
        .arg("-C")
        .arg(top)
        .args(["ls-tree", "-r", "-l", "-z", "HEAD"])
        .output()
        .ok()?;
    out.status.success().then(|| sum_tree_sizes(&out.stdout))
}

/// The sizes in `git ls-tree -r -l -z` output (`MODE TYPE OID SIZE\tPATH` records); a
/// submodule's `-` counts nothing.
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
#[path = "session_move_origin_tests.rs"]
mod origin_tests;
#[cfg(test)]
#[path = "session_move_tests.rs"]
mod tests;

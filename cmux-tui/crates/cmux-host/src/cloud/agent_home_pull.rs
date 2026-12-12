//! A fresh Cloud chat's agent home (hq `plans/cloud/agent-memory-follows-user.md`, step 5):
//! the agent socket line `{"agent_home_pull": {}}`, which the session host sends before it
//! spawns a harness, becomes one bounded `cmux link memory pull` as root. The pull writes the
//! person's user-wide carried files (their `~/.claude/CLAUDE.md`) into the work user's home,
//! reading the platform's `/v1/agent-home` as this machine's own `vm` install. With no
//! capability, the platform gives that bearer the user-wide entries only (cmux-platform
//! `docs/agent-home.md`).
//!
//! The caller supplies nothing. The machine picks its own origin, bearer and user, so an agent
//! on the machine cannot steer the read. The reply carries the exit and the milliseconds,
//! never the bearer or the pull's output.
//!
//! A pull that exits 1 left files the person revoked in place (`memory.rs`): the reply says
//! `refuse`, and the session host refuses the start. Any other failure (a timeout, the setting
//! off, the platform out of reach) is only noted, and the chat starts with the home it has.
//!
//! The first pull runs when the machine binds, not when the first chat starts ([`Pulls`]): the
//! bind names the person, so the pull is theirs, and its bearer mint and platform read (1.3 to
//! 3.1 s in the prod journey, and the whole 7 s wait in 2 of 6 runs, 2026-12-01) leave the
//! start's path. Once one of this person's pulls ended good, the home on disk is whole (the pull
//! writes each file to a part file and renames it in place, `memory.rs`), so every later start is
//! answered from it at once, however long ago that was, and a new pull runs behind the start: the
//! next start reads what it brought. A start waits only for the person's first pull on this
//! machine, or after a pull that left revoked files in place (`refuse`). Until 2026-12-04 a done
//! pull answered only within 120 s and only one start, so a machine idle for longer paid the whole
//! pull on its next start (3.6 s warm, 6.9 s on a new machine, cmux#73990). A file the person
//! revoked since the last pull can reach that one start; the pull behind it clears it seconds later.
//!
//! The minter answers such a start before it queues the ask ([`answer_from_last`],
//! `github_minter.rs`), so it never waits behind another ask's mint or for its own bearer.

use std::io::Read;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::client::{CloudClient, Http};
use super::github;
use super::github_minter::Stop;

/// The socket line's key.
pub const REQUEST_KEY: &str = "agent_home_pull";
/// How long one pull may run before it is stopped and the chat starts without it.
pub const PULL_BOUND: Duration = Duration::from_secs(5);
/// The image's `cmux` (the binary that carries `cmux link memory`).
pub const CMUX_BIN: &str = "/opt/cmux/current/bin/cmux";
/// The env var the pull reads its bearer from (never an argument, so `ps` never shows it).
pub const TOKEN_ENV: &str = "CMUX_AGENT_HOME_TOKEN";
/// The most of the pull's stderr kept for the journal line.
const STDERR_KEPT: usize = 512;

/// The `agent_home_pull` object of a socket line: it takes no fields.
pub fn check_ask(value: &Value) -> Result<(), String> {
    match value {
        Value::Null => Ok(()),
        Value::Object(fields) if fields.is_empty() => Ok(()),
        _ => {
            Err("agent_home_pull takes no fields; the machine pulls its own person's home.".into())
        }
    }
}

/// One pull, ready to run off the minter thread.
pub struct Job {
    pub origin: String,
    pub token: String,
    pub bin: PathBuf,
    pub user: String,
    pub bound: Duration,
}

/// The job for an ask, or its refusal: the bearer is minted on the minter thread (the one
/// place that holds the client), and the pull then runs on its own thread.
pub fn prepare<H: Http>(
    client: Option<&mut CloudClient<H>>,
    ask: Result<(), String>,
    now_wall_ms: u64,
) -> Result<Job, Value> {
    if let Err(why) = ask {
        return Err(github::refusal("request.invalid", &why));
    }
    let Some(client) = client else {
        return Err(github::transient_refusal(
            "vm.unbound",
            "This machine is not bound to cmux Cloud yet.",
        ));
    };
    let origin = client.bound().env.platform_origin().to_owned();
    let token = client.token(now_wall_ms).map_err(|_| {
        github::transient_refusal("auth.unavailable", "This machine has no cmux Cloud bearer now.")
    })?;
    Ok(Job {
        origin,
        token,
        bin: PathBuf::from(CMUX_BIN),
        user: crate::daemon_spec::WORK_USER.to_owned(),
        bound: PULL_BOUND,
    })
}

/// What came before the pull's own clock: the ms its ask waited behind the minter's other asks,
/// and the ms the bearer took to mint. The reply carries both beside the pull's `ms`, so a slow
/// `agent_home` in a start's `timings_ms` names which of the three it was.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Waited {
    pub queued_ms: u64,
    pub mint_ms: u64,
}

impl Waited {
    /// The queue wait, from when the ask was queued until now.
    pub fn since(queued: Instant) -> Waited {
        Waited { queued_ms: elapsed_ms(queued), mint_ms: 0 }
    }

    /// With the mint, from `minting` until now.
    pub fn minted(self, minting: Instant) -> Waited {
        Waited { mint_ms: elapsed_ms(minting), ..self }
    }

    /// `reply` with `queued_ms` and `mint_ms` added (a reply that is not an object stays as it is).
    pub fn noted(self, mut reply: Value) -> Value {
        if let Some(fields) = reply.as_object_mut() {
            fields.insert("queued_ms".into(), json!(self.queued_ms));
            fields.insert("mint_ms".into(), json!(self.mint_ms));
        }
        reply
    }
}

/// The pull's arguments (no bearer: it goes in [`TOKEN_ENV`]).
pub fn argv(job: &Job) -> Vec<String> {
    ["link", "memory", "pull", "--head", &job.origin, "--user", &job.user]
        .map(str::to_owned)
        .to_vec()
}

/// How one pull ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    Exited(i32),
    /// Killed by a signal, or no exit code.
    Signaled,
    TimedOut,
    NotStarted,
}

/// The reply line for an outcome after `ms`.
pub fn reply_for(outcome: &Outcome, ms: u64) -> Value {
    match outcome {
        Outcome::Exited(0) => json!({"ok": true, "exit": 0, "ms": ms}),
        Outcome::Exited(1) => json!({
            "ok": false, "exit": 1, "ms": ms, "refuse": true,
            "code": "agent_home.not_cleared",
            "message": "Files the person revoked could not be cleared from this machine's agent home.",
        }),
        Outcome::Exited(code) => json!({
            "ok": false, "exit": code, "ms": ms, "refuse": false,
            "code": "agent_home.pull_failed", "message": "The agent home pull failed; the chat starts without it.",
        }),
        Outcome::Signaled => json!({
            "ok": false, "ms": ms, "refuse": false,
            "code": "agent_home.pull_failed", "message": "The agent home pull was stopped.",
        }),
        Outcome::TimedOut => json!({
            "ok": false, "ms": ms, "refuse": false,
            "code": "agent_home.timeout", "message": "The agent home pull ran past its bound; the chat starts without it.",
        }),
        Outcome::NotStarted => json!({
            "ok": false, "ms": ms, "refuse": false,
            "code": "agent_home.unavailable", "message": "This machine could not run the agent home pull.",
        }),
    }
}

/// Runs one pull to its end or its bound. The pull leads its own process group, and its
/// [`cmux_process::Child`] owns it: past the bound, dropping it ends the group and reaps it.
pub fn run(job: &Job) -> (Outcome, u64, String) {
    let started = Instant::now();
    let child = cmux_process::Command::new(&job.bin)
        .args(argv(job))
        .env(TOKEN_ENV, &job.token)
        .env_remove("CMUX_AGENT_HOME_CAPABILITY")
        .process_group(0)
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::piped())
        .spawn();
    let Ok(mut child) = child else {
        return (Outcome::NotStarted, elapsed_ms(started), String::new());
    };
    let stderr = child.stderr.take().and_then(|mut pipe| {
        std::thread::Builder::new()
            .name("cmux-host-agent-home-err".into())
            .stack_size(64 * 1024)
            .spawn(move || {
                let mut kept = Vec::new();
                let mut chunk = [0u8; 4096];
                while let Ok(n) = pipe.read(&mut chunk) {
                    if n == 0 {
                        break;
                    }
                    kept.extend_from_slice(chunk.get(..n).unwrap_or_default());
                    if kept.len() > STDERR_KEPT {
                        kept.drain(..kept.len() - STDERR_KEPT);
                    }
                }
                String::from_utf8_lossy(&kept).into_owned()
            })
            .ok()
    });
    let outcome = match child.wait_timeout(job.bound) {
        Ok(Some(status)) => status.code().map_or(Outcome::Signaled, Outcome::Exited),
        Ok(None) => Outcome::TimedOut,
        Err(_) => Outcome::Signaled,
    };
    // Still running (a timeout or a failed wait): the drop ends its group and reaps it.
    drop(child);
    // A pull stopped at its bound may leave a process holding the pipe: its tail is not waited for.
    let tail = match (&outcome, stderr) {
        (Outcome::TimedOut, _) | (_, None) => String::new(),
        (_, Some(reader)) => reader.join().unwrap_or_default(),
    };
    (outcome, elapsed_ms(started), tail)
}

fn elapsed_ms(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_millis()).unwrap_or(u64::MAX)
}

/// The journal line for one pull: outcome and ms, and the pull's stderr tail with anything
/// that looks like a credential dropped.
pub fn note_for(outcome: &Outcome, ms: u64, tail: &str) -> String {
    let tail: String = tail
        .lines()
        .filter(|line| !super::github_status::looks_secret(line))
        .collect::<Vec<_>>()
        .join(" | ");
    format!(
        "agent_home_pull: {outcome:?} in {ms} ms{}",
        if tail.is_empty() { String::new() } else { format!(": {tail}") }
    )
}

/// One finished pull.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ran {
    pub outcome: Outcome,
    pub ms: u64,
    pub at: Instant,
}

#[derive(Debug, Default)]
struct State {
    /// The bound person (`team/user` of the bind): a bind of someone else starts over.
    who: Option<String>,
    /// Bumped when the person changes, so a pull of the one before lands nowhere.
    generation: u64,
    running: bool,
    /// This person's latest finished pull.
    last: Option<Ran>,
    /// This person's latest pull that ended good: the home on disk is whole since.
    good: Option<Ran>,
}

/// The bound person's pulls: at most one runs at a time. The minter starts one at each bind and
/// one behind each start; a start is answered from the last good one when there is one, else it
/// waits for the running one (or one it starts).
#[derive(Debug, Default)]
pub struct Pulls {
    state: Mutex<State>,
    done: Condvar,
}

impl Pulls {
    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The machine is bound to `who` (`team/user`): a different person than before forgets
    /// every pull of the one before. The same person (a bind again after a restart or a resume)
    /// keeps them.
    pub fn bind(&self, who: &str) {
        let mut state = self.lock();
        if state.who.as_deref() == Some(who) {
            return;
        }
        let generation = state.generation.wrapping_add(1);
        *state = State { who: Some(who.to_owned()), generation, ..State::default() };
        drop(state);
        self.done.notify_all();
    }

    /// Runs `job` on its own thread unless a pull runs already; true when one runs after.
    pub fn start(self: &Arc<Self>, job: Job, log: fn(&str)) -> bool {
        self.start_with(job, log, run)
    }

    fn start_with(
        self: &Arc<Self>,
        job: Job,
        log: fn(&str),
        pull: fn(&Job) -> (Outcome, u64, String),
    ) -> bool {
        let mut state = self.lock();
        if state.running {
            return true;
        }
        state.running = true;
        let generation = state.generation;
        drop(state);
        let pulls = Arc::clone(self);
        let started =
            std::thread::Builder::new().name("cmux-host-agent-home".into()).spawn(move || {
                let (outcome, ms, tail) = pull(&job);
                log(&note_for(&outcome, ms, &tail));
                let mut state = pulls.lock();
                if state.generation == generation {
                    let ran = Ran { outcome, ms, at: Instant::now() };
                    if ran.outcome == Outcome::Exited(0) {
                        state.good = Some(ran.clone());
                    }
                    state.last = Some(ran);
                    state.running = false;
                }
                drop(state);
                pulls.done.notify_all();
            });
        if started.is_err() {
            log("agent_home_pull: could not start its thread");
            let mut state = self.lock();
            if state.generation == generation {
                state.running = false;
            }
            return false;
        }
        true
    }

    /// The last good pull, when it answers a start now: one of this person's pulls ended good
    /// and the latest one did not leave revoked files in place. Its age does not matter.
    pub fn last_good(&self) -> Option<Ran> {
        let state = self.lock();
        let refused = state.last.as_ref().is_some_and(|ran| ran.outcome == Outcome::Exited(1));
        if refused { None } else { state.good.clone() }
    }

    /// The running pull's end, waiting at most `wait`; the last one's when none runs.
    pub fn wait(&self, wait: Duration) -> Option<Ran> {
        let state = self.lock();
        let (state, _) = self
            .done
            .wait_timeout_while(state, wait, |s| s.running)
            .unwrap_or_else(PoisonError::into_inner);
        if state.running { None } else { state.last.clone() }
    }
}

/// Answers one start from the last good pull, when there is one: true when it did (the caller
/// then runs a pull behind it). It never mints, reads the platform or waits for a pull.
pub fn answer_from_last(
    pulls: &Pulls,
    waited: Waited,
    stream: &mut UnixStream,
    stop: &Stop,
    write: impl Fn(&mut UnixStream, &Value) -> std::io::Result<()>,
) -> bool {
    let Some(good) = pulls.last_good() else { return false };
    let mut reply = waited.noted(reply_for(&good.outcome, good.ms));
    if let Some(fields) = reply.as_object_mut() {
        fields.insert("prefetched".into(), json!(true));
        fields.insert("age_ms".into(), json!(elapsed_ms(good.at)));
    }
    let stopped = stop.lock();
    let reply = if *stopped {
        github::refusal("vm.agent_stopping", "the Cloud agent is stopping")
    } else {
        reply
    };
    let _ = write(stream, &reply);
    drop(stopped);
    true
}

/// One start's ask, answered from the bound person's pulls: at once from the last good pull (a
/// new pull then runs behind it), else when the running pull (or one started now) ends.
pub fn answer(
    pulls: &Arc<Pulls>,
    job: Job,
    waited: Waited,
    mut stream: UnixStream,
    stop: Arc<Stop>,
    log: fn(&str),
    write: fn(&mut UnixStream, &Value) -> std::io::Result<()>,
) {
    if answer_from_last(pulls, waited, &mut stream, &stop, write) {
        pulls.start(job, log);
        return;
    }
    let send = move |stream: &mut UnixStream, reply: Value| {
        let stopped = stop.lock();
        let reply = if *stopped {
            github::refusal("vm.agent_stopping", "the Cloud agent is stopping")
        } else {
            reply
        };
        let _ = write(stream, &reply);
        drop(stopped);
    };
    let bound = job.bound;
    if !pulls.start(job, log) {
        return send(&mut stream, waited.noted(reply_for(&Outcome::NotStarted, 0)));
    }
    let pulls = Arc::clone(pulls);
    let waiter =
        std::thread::Builder::new().name("cmux-host-agent-home-wait".into()).spawn(move || {
            // The pull's own bound, plus its reap: a pull never runs longer.
            let reply = match pulls.wait(bound + Duration::from_secs(1)) {
                Some(ran) => reply_for(&ran.outcome, ran.ms),
                None => reply_for(&Outcome::TimedOut, elapsed_ms_of(bound)),
            };
            send(&mut stream, waited.noted(reply));
        });
    if waiter.is_err() {
        log("agent_home_pull: could not start its wait");
    }
}

fn elapsed_ms_of(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

#[cfg(test)]
pub(super) fn start_with_for_tests(
    pulls: &Arc<Pulls>,
    job: Job,
    pull: fn(&Job) -> (Outcome, u64, String),
) -> bool {
    pulls.start_with(job, |_| {}, pull)
}

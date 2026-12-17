//! `acpmux machine broker-forward OWNER... --socket PATH` (RFD 0127 cut 2): a lane machine's own
//! socket for its lane-gh broker that runs over the held carrier link instead of an `ssh -R`
//! forward. Each connection to PATH opens one `_acpmux/remote.pipe`
//! `{machine: OWNER, service: "lane-gh-broker"}` on this machine's daemon and carries its bytes,
//! so `LANE_GH_SOCKET=PATH lane-gh ...` uses it. It reaches the daemon fresh each time, so it
//! outlives a daemon restart. Opt-in: the `ssh -R` socket stays where `lane-gh` looks by default.
//!
//! Several owners (fleet-dogfoods-remote move 3, failure class 5): with more than one OWNER the
//! forward fails over between them, which the fleet does today with a primary broker and cold
//! standbys that take a machine over only after two empty 60 s checks.
//!
//! - **Chosen by progress, not by the link.** Every [`HEALTH_EVERY`] each owner gets a real
//!   lane-gh `ping` through its own pipe, and counts healthy only when the broker answers
//!   `"ok": true` within [`HEALTH_BOUND`]. A link that is up in front of a stalled broker (the
//!   2026-11-22 class: pings 170 s) counts as down.
//! - **A connection goes to the first healthy owner**, in the order given, then to owners not
//!   checked yet, then to the rest. An owner whose pipe will not open is marked down at once and
//!   the next is tried. Opening a pipe sends none of the client's bytes, so moving on can never
//!   run a call twice; once a byte is sent the call stays with that owner.
//! - **Owner records are stored with the peer**: [`OwnerRecord`] rows (healthy, round trip, when
//!   checked, last error, calls carried) in `~/.acpmux/broker-owners/<socket name>.json`, written
//!   after each check, so a restart starts from the last pick and `cat` shows why it was made.
//!
//! - **Per repo.** A broker can be up and still hold no store for a repo (a warm standby whose
//!   store was never seeded answered "Repository not found" for one repo for 30 min,
//!   2026-12-09 20:44Z). Each check keeps the ping's `repos_unready` (hq#53032), and a
//!   call's answer that says the broker holds no store for its repo marks that owner for that repo
//!   for [`UNSERVED_HOLD`]. A connection whose request names a `repo` tries such owners last, so
//!   the next call for the repo re-picks instead of staying pinned to that broker.
//!
//! `lane-gh` speaks first (one request line, then the broker's reply), so each connection's
//! first bytes go with its `remote.pipe` as `early` bytes and ride right behind the stream's
//! OPEN: the reply comes one relay round trip after the connect, not two (the OPEN's answer,
//! then the request and its reply). A daemon from before `early` carries them after its reply.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, anyhow};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};

use crate::rpc::{Message, method};

/// How often every owner gets a progress check.
pub const HEALTH_EVERY: Duration = Duration::from_secs(15);
/// How long a check's pipe and ping may take before the owner counts as down. A healthy broker
/// answers a ping in about 0.2 s (RFD 0039: `lane-gh check` p50 0.22 s, p90 0.30 s on cmux-cp-1);
/// one past this is too slow to send calls to while another owner answers.
pub const HEALTH_BOUND: Duration = Duration::from_secs(5);
/// How long opening one owner's pipe may take for a connection before the next owner is tried.
pub const OPEN_BOUND: Duration = Duration::from_secs(5);
/// An open slower than this is a slow circuit to that owner (a relay whose route stalls): its
/// time counts as the owner's round trip until the next check, so the next connection goes to a
/// faster healthy owner at once instead of up to [`HEALTH_EVERY`] later. A good open over the
/// relay takes 0.1-0.5 s; lane-gh gives a ping 3 s before it asks a standby. Seen: the route to
/// the relay took 7-10 s while other routes took 0.03 s; the home owner's circuits rode the
/// relay and the standby's ran direct, and pings through the forward went unanswered in 3 s.
pub const SLOW_OPEN: Duration = Duration::from_secs(1);
/// Failed checks in a row (45 s) before the next check has the daemon cut its kept circuit to the
/// owner and dial a new one: a circuit whose far end vanished unclosed left every ping unanswered.
pub const REDIAL_AFTER_MISSES: u32 = 3;
/// How long `acpmux machine broker-forward` may go without one good check of any owner before it
/// exits for its launcher (a KeepAlive agent, or the next call that starts one) to start it
/// again. On one lane Mac (2026-12-15/16) a forward failed every check to both owners for 28 h
/// ("the relay closed the circuit (close 1011: circuit peer disconnected)", "no ping answer
/// within 5 s"): its `fresh` redial asks the daemon to cut the kept circuit, and that Mac's
/// daemon predated `fresh`, so it was never cut. Killed, the forward's restart reached the broker
/// in 20 s. Detector: `a_forward_that_reaches_no_owner_for_the_backstop_is_due_a_restart`.
pub const UNREACHED_EXIT: Duration = Duration::from_secs(600);
/// How long a call's "no store for this repo" answer keeps that owner last for the repo, without
/// a ping that lists it: a broker from before `repos_unready` says so only in its answers.
pub const UNSERVED_HOLD: Duration = Duration::from_secs(600);
/// What in a broker's error says it holds no store for the call's repo (lane-gh's
/// `REPO_UNSERVED_MARKS`, cmux-infra#3769).
pub const REPO_UNSERVED_MARKS: [&str; 3] =
    ["Repository not found", "store not ready", "repo store missing"];
/// The most of an answer's first bytes read for its verdict; the rest streams unread.
const ANSWER_SNIFF_BYTES: usize = 64 * 1024;

/// What this forward knows of one owner (module docs).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OwnerRecord {
    pub owner: String,
    /// The last check's verdict; `None` until one ran.
    pub healthy: Option<bool>,
    /// The last good check's pipe-and-ping round trip.
    pub rtt_ms: Option<u64>,
    /// When the last check ended (unix seconds).
    pub checked_at: Option<u64>,
    /// Why the last failed check or open failed.
    pub error: Option<String>,
    /// Connections carried to this owner since this forward started.
    pub carried: u64,
    /// Repos the last good ping named not ready, and why (`repos_unready`, hq#53032).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub repos_unready: BTreeMap<String, String>,
    /// Repos a call through this owner was answered "no store" for, and when (unix seconds).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub repos_unserved: BTreeMap<String, u64>,
    /// When the last good check ended (unix seconds), so a watcher reads how long the owner has
    /// been out of reach (`checkedAt` moves on every check, good or not).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ok_at: Option<u64>,
    /// Failed checks and opens in a row; a good check clears it.
    #[serde(skip)]
    pub misses: u32,
}

impl OwnerRecord {
    /// Whether this owner's broker said, by its ping or a call's answer, it cannot serve `repo`.
    pub fn cannot_serve(&self, repo: &str, now: u64) -> bool {
        self.repos_unready.contains_key(repo)
            || self
                .repos_unserved
                .get(repo)
                .is_some_and(|at| now.saturating_sub(*at) < UNSERVED_HOLD.as_secs())
    }
}

/// The owners in the order given, and what is known of each.
/// Round-trip slack (ms) added to twice the best owner's before a healthy owner counts as slower.
const RTT_BAND_MS: u64 = 25;

#[derive(Debug)]
pub struct Owners {
    records: Mutex<Vec<OwnerRecord>>,
    file: Option<PathBuf>,
    /// When this forward started (unix seconds): the backstop's clock before any good check.
    started: u64,
}

impl Owners {
    pub fn new(owners: &[String], file: Option<PathBuf>) -> Self {
        // A record left by an earlier run of this forward seeds the verdicts, never the order.
        let saved: Vec<OwnerRecord> = file
            .as_deref()
            .and_then(|f| std::fs::read(f).ok())
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        let mut seen = std::collections::HashSet::new();
        let records = owners
            .iter()
            .filter(|o| seen.insert(o.as_str()))
            .map(|o| {
                let old = saved.iter().find(|r| &r.owner == o);
                OwnerRecord {
                    owner: o.clone(),
                    healthy: old.and_then(|r| r.healthy),
                    rtt_ms: old.and_then(|r| r.rtt_ms),
                    checked_at: old.and_then(|r| r.checked_at),
                    error: old.and_then(|r| r.error.clone()),
                    carried: 0,
                    repos_unready: old.map(|r| r.repos_unready.clone()).unwrap_or_default(),
                    repos_unserved: old.map(|r| r.repos_unserved.clone()).unwrap_or_default(),
                    ok_at: old.and_then(|r| r.ok_at),
                    misses: 0,
                }
            })
            .collect();
        Self { records: Mutex::new(records), file, started: now_s() }
    }

    /// How long, at `now` (unix seconds), since any owner last answered a check, counted from
    /// this forward's start when none has since (a saved `okAt` from an earlier run counts only
    /// past the start, so a restart gets its own [`UNREACHED_EXIT`]).
    pub fn unreached_for(&self, now: u64) -> Duration {
        let last_ok = self.lock().iter().filter_map(|r| r.ok_at).max().unwrap_or(0);
        Duration::from_secs(now.saturating_sub(last_ok.max(self.started)))
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Vec<OwnerRecord>> {
        self.records.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The owners a connection tries, in turn: healthy, then unchecked, then down, each group
    /// in the order given. Among the healthy, the fastest ones come first: an owner whose last
    /// round trip is within twice the best's (plus [`RTT_BAND_MS`]) keeps the given order, a
    /// slower one goes behind them. Leo: a carrier sent 99 of 100 calls to the first owner at
    /// 643 ms while a healthy second owner answered in 76 ms.
    pub fn order(&self) -> Vec<String> {
        self.order_for(None)
    }

    /// [`Self::order`] for a call on `repo`: an owner whose broker said it cannot serve the repo
    /// (its ping's `repos_unready`, or a call's "Repository not found" within [`UNSERVED_HOLD`])
    /// goes behind every other owner, down ones included, and is tried only when none is left.
    pub fn order_for(&self, repo: Option<&str>) -> Vec<String> {
        let now = now_s();
        let records = self.lock();
        let best =
            records.iter().filter(|r| r.healthy == Some(true)).filter_map(|r| r.rtt_ms).min();
        let rank = |r: &OwnerRecord| match r.healthy {
            _ if repo.is_some_and(|repo| r.cannot_serve(repo, now)) => 4,
            Some(true) => match (best, r.rtt_ms) {
                (Some(best), Some(rtt))
                    if rtt > best.saturating_mul(2).saturating_add(RTT_BAND_MS) =>
                {
                    1
                }
                _ => 0,
            },
            None => 2,
            Some(false) => 3,
        };
        let mut ranked: Vec<(usize, &OwnerRecord)> = records.iter().map(|r| (rank(r), r)).collect();
        ranked.sort_by_key(|(rank, _)| *rank);
        ranked.into_iter().map(|(_, r)| r.owner.clone()).collect()
    }

    pub fn records(&self) -> Vec<OwnerRecord> {
        self.lock().clone()
    }

    /// A check's or an open's verdict on `owner`.
    pub fn note(&self, owner: &str, verdict: Result<Duration, String>) {
        let mut records = self.lock();
        let Some(r) = records.iter_mut().find(|r| r.owner == owner) else { return };
        r.checked_at = Some(now_s());
        match verdict {
            Ok(rtt) => {
                r.healthy = Some(true);
                r.rtt_ms = Some(u64::try_from(rtt.as_millis()).unwrap_or(u64::MAX));
                r.ok_at = r.checked_at;
                r.error = None;
                r.misses = 0;
            }
            Err(why) => {
                r.healthy = Some(false);
                r.error = Some(why);
                r.misses = r.misses.saturating_add(1);
            }
        }
    }

    pub fn needs_redial(&self, owner: &str) -> bool {
        self.lock().iter().any(|r| r.owner == owner && r.misses >= REDIAL_AFTER_MISSES)
    }

    pub fn note_redial(&self, owner: &str) {
        if let Some(r) = self.lock().iter_mut().find(|r| r.owner == owner) {
            r.misses = 0;
        }
    }

    /// A connection's open to `owner` took `took`: one past [`SLOW_OPEN`] raises the owner's round
    /// trip to it (never lowers it), so [`Self::order`] puts it behind a faster healthy owner until
    /// the next check measures it again. Its health is left to the checks.
    pub fn note_open(&self, owner: &str, took: Duration) {
        if took < SLOW_OPEN {
            return;
        }
        let ms = u64::try_from(took.as_millis()).unwrap_or(u64::MAX);
        let mut records = self.lock();
        let Some(r) = records.iter_mut().find(|r| r.owner == owner) else { return };
        if !matches!(r.rtt_ms, Some(rtt) if rtt >= ms) {
            r.rtt_ms = Some(ms);
        }
    }

    /// A good ping's `repos_unready`: replaces what the last one said.
    pub fn note_unready(&self, owner: &str, unready: BTreeMap<String, String>) {
        if let Some(r) = self.lock().iter_mut().find(|r| r.owner == owner) {
            r.repos_unready = unready;
        }
    }

    /// A call's answer on `repo` through `owner`: `Some(why)` when it said the broker holds no
    /// store for the repo (the owner goes last for it), `None` when it served the repo.
    pub fn note_answer(&self, owner: &str, repo: &str, unserved: Option<&str>) {
        let mut records = self.lock();
        let Some(r) = records.iter_mut().find(|r| r.owner == owner) else { return };
        match unserved {
            Some(why) => {
                eprintln!(
                    "broker-forward: ALARM {owner} holds no store for {repo} ({}); its calls go \
                     to the next owner",
                    why.chars().take(160).collect::<String>()
                );
                r.repos_unserved.insert(repo.to_owned(), now_s());
            }
            None => {
                r.repos_unserved.remove(repo);
            }
        }
    }

    fn carried(&self, owner: &str) {
        if let Some(r) = self.lock().iter_mut().find(|r| r.owner == owner) {
            r.carried += 1;
        }
    }

    /// Write the records beside the peer state; a failed write costs only the record.
    pub fn save(&self) {
        let Some(file) = &self.file else { return };
        let body = match serde_json::to_vec_pretty(&self.records()) {
            Ok(b) => b,
            Err(_) => return,
        };
        if let Some(dir) = file.parent() {
            let _ = crate::home_fs::create_dirs(dir);
        }
        let tmp = file.with_extension("json.tmp");
        if crate::home_fs::write(&tmp, body).is_ok() {
            let _ = crate::home_fs::rename(&tmp, file);
        }
    }
}

fn now_s() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// Where the owner records of the forward listening at `socket` live.
pub fn records_file(socket: &Path) -> PathBuf {
    let name = socket.file_name().and_then(|n| n.to_str()).unwrap_or("broker");
    crate::config::home().join("broker-owners").join(format!("{name}.json"))
}

pub async fn run(owners: Vec<String>, socket: PathBuf) -> Result<()> {
    if owners.is_empty() {
        return Err(anyhow!("broker-forward needs at least one OWNER"));
    }
    // The build before this one handed its listening socket over when an update replaced it
    // (`exe_handover.rs`): take that one, so no connect found the socket gone.
    let listener = match crate::exe_handover::inherited_listener(&socket) {
        Some(handed) => UnixListener::from_std(handed).context("the handed-over socket")?,
        None => bind(&socket)?,
    };
    let owners = Arc::new(Owners::new(&owners, Some(records_file(&socket))));
    eprintln!(
        "broker-forward: {} reaches the lane-gh broker of {} over the carrier",
        socket.display(),
        owners.order().join(", then ")
    );
    let daemon = crate::config::socket_path();
    tokio::spawn(backstop(owners.clone(), socket.clone(), socket_id(&socket)));
    let watch = crate::exe_handover::ExeWatch::current();
    let listener = serve_watching(listener, owners.clone(), daemon.clone(), watch.as_ref()).await?;
    let (Some(watch), Ok(handed)) = (watch, listener.into_std()) else {
        return Err(anyhow!("broker-forward: the listener could not be handed over"));
    };
    owners.save();
    eprintln!("broker-forward: the binary was replaced; the new build takes {}", socket.display());
    let why = crate::exe_handover::exec_keeping(&watch, &handed, &socket);
    // The new build did not start: serve on, on this one.
    eprintln!("broker-forward: the new build did not start ({why}); serving on");
    let listener = UnixListener::from_std(handed).context("the listener kept")?;
    serve(listener, owners, daemon).await
}

/// Why this forward should end now: no owner answered a check for [`UNREACHED_EXIT`] (its
/// launcher starts a fresh one, which is what healed a 28 h outage on a lane Mac), or another
/// forward took its socket path (`mine` is the socket file this one bound). A forward behind an
/// unlinked socket reaches no client and only pings the owners: on one lane Mac three such
/// forwards lived 3.5 days beside the one that held the path, each pinging its owner every 15 s.
/// Detector: `a_forward_whose_socket_was_taken_is_due_an_exit`.
pub(crate) fn backstop_verdict(
    owners: &Owners,
    socket: &Path,
    mine: Option<(u64, u64)>,
    now: u64,
) -> Option<String> {
    let unreached = owners.unreached_for(now);
    if unreached >= UNREACHED_EXIT {
        return Some(format!(
            "no owner answered a check in {} s; exiting so the launcher starts a fresh forward",
            unreached.as_secs()
        ));
    }
    if mine.is_some() && socket_id(socket) != mine {
        return Some(format!(
            "{} is no longer this forward's socket (another took the path); exiting",
            socket.display()
        ));
    }
    None
}

/// [`backstop_verdict`] every [`HEALTH_EVERY`]; ends the process on one (the CLI forward only:
/// the daemon-held forward and the fallback never run this).
async fn backstop(owners: Arc<Owners>, socket: PathBuf, mine: Option<(u64, u64)>) {
    loop {
        tokio::time::sleep(HEALTH_EVERY).await;
        if let Some(why) = backstop_verdict(&owners, &socket, mine, now_s()) {
            owners.save();
            eprintln!("broker-forward: {why}");
            std::process::exit(75);
        }
    }
}

/// How long a replaced forward waits for its calls in flight before it hands the socket over;
/// connections that come meanwhile wait in the socket's queue for the new build.
const DRAIN_BOUND: Duration = Duration::from_secs(120);

/// The checks every [`HEALTH_EVERY`] and one task per connection, until the listener fails.
async fn serve(listener: UnixListener, owners: Arc<Owners>, daemon: PathBuf) -> Result<()> {
    serve_watching(listener, owners, daemon, None).await.map(|_| ())
}

/// [`serve`], until the binary `watch` names is replaced: then the listener, for the new build.
pub(crate) async fn serve_watching(
    listener: UnixListener,
    owners: Arc<Owners>,
    daemon: PathBuf,
    watch: Option<&crate::exe_handover::ExeWatch>,
) -> Result<UnixListener> {
    use std::sync::atomic::{AtomicUsize, Ordering};
    // The checks and one task per connection, owned by this call: they end when it does.
    let tasks = cmux_scope::Scope::new("machine broker-forward");
    {
        let owners = owners.clone();
        let daemon = daemon.clone();
        tasks.spawn_until_cancelled("broker-forward health", async move {
            loop {
                check_all(&owners, &daemon).await;
                tokio::time::sleep(HEALTH_EVERY).await;
            }
        });
    }
    let inflight = Arc::new(AtomicUsize::new(0));
    loop {
        let accepted =
            tokio::time::timeout(crate::exe_handover::EXE_CHECK, listener.accept()).await;
        let replaced = watch.is_some_and(crate::exe_handover::ExeWatch::replaced);
        if let Ok(accepted) = accepted {
            let (conn, _) = accepted.context("accept")?;
            let owners = owners.clone();
            let daemon = daemon.clone();
            let inflight = inflight.clone();
            inflight.fetch_add(1, Ordering::SeqCst);
            tasks.spawn_until_cancelled("broker-forward connection", async move {
                if let Err(e) = carry_any(conn, &owners, &daemon).await {
                    eprintln!("broker-forward: {e:#}");
                }
                inflight.fetch_sub(1, Ordering::SeqCst);
            });
        }
        if replaced {
            // No more accepts here: the calls in flight finish on this build, and the
            // connections that come meanwhile wait in the queue for the next one.
            let deadline = Instant::now() + DRAIN_BOUND;
            while inflight.load(Ordering::SeqCst) > 0 && Instant::now() < deadline {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            return Ok(listener);
        }
    }
}

// RFD 0060 Weft move 3, behind `laneGhCarrier` (off by default): the daemon holds the same forward,
// so a lane machine's lane-gh calls stop riding the broker's `ssh -R` forward (its deaths: 8 to 24
// an hour before the own-master change, counted by the broker's `forward_deaths`) and ride the
// carrier circuit the daemon already keeps. Agent sessions are pointed at it by `LANE_GH_SOCKET`
// (`agent/command.rs`) only while an owner is healthy, so a forward with no broker behind it never
// takes a session off the ssh socket that works.

/// The one forward this daemon holds, once `laneGhCarrier` started it.
static HELD: std::sync::OnceLock<(PathBuf, Arc<Owners>)> = std::sync::OnceLock::new();

/// Where the daemon-held forward listens: `~/.cache/lane-gh/carrier.sock`, beside the `ssh -R`
/// socket `lane-gh` looks for by default (`broker.sock`).
pub fn held_socket_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".cache")
        .join("lane-gh")
        .join("carrier.sock")
}

/// Start the daemon-held forward to `owners` at `socket`, once per daemon: a second call (a
/// re-join) leaves the first. False when one is held already, there are no owners, or the socket
/// cannot be bound (logged). The forward is one of `scope`'s tasks (the hub's), so it ends with it.
pub fn hold(scope: &cmux_scope::Scope, owners: &[String], socket: PathBuf) -> bool {
    if owners.is_empty() || HELD.get().is_some() {
        return false;
    }
    let listener = match bind(&socket) {
        Ok(l) => l,
        Err(e) => {
            tracing::warn!("lane-gh carrier forward off: {e:#}");
            return false;
        }
    };
    let owners = Arc::new(Owners::new(owners, Some(records_file(&socket))));
    if HELD.set((socket.clone(), owners.clone())).is_err() {
        return false;
    }
    tracing::info!(
        "lane-gh carrier forward: {} reaches the broker of {} (laneGhCarrier)",
        socket.display(),
        owners.order().join(", then ")
    );
    let daemon = crate::config::socket_path();
    scope.spawn_until_cancelled("lane-gh carrier forward", async move {
        if let Err(e) = serve(listener, owners, daemon).await {
            tracing::warn!("lane-gh carrier forward ended: {e:#}");
        }
    });
    true
}

/// The held forward's socket while an owner's broker answered its last check; None when no
/// forward is held, or none of its owners is healthy (a new session then keeps lane-gh's default).
pub fn healthy_held_socket() -> Option<PathBuf> {
    let (socket, owners) = HELD.get()?;
    healthy_socket(socket, owners)
}

fn healthy_socket(socket: &Path, owners: &Owners) -> Option<PathBuf> {
    owners.records().iter().any(|r| r.healthy == Some(true)).then(|| socket.to_path_buf())
}

/// One progress check of every owner, at once, then the records written.
pub async fn check_all(owners: &Owners, daemon: &Path) {
    let names = owners.records().into_iter().map(|r| r.owner).collect::<Vec<_>>();
    let checks = names.iter().map(|o| async move {
        let fresh = owners.needs_redial(o);
        if fresh {
            eprintln!("broker-forward: {o} failed {REDIAL_AFTER_MISSES} checks in a row; this check dials a new circuit");
            owners.note_redial(o);
        }
        (o, check_ping_with(o, daemon, fresh).await)
    });
    for (owner, verdict) in futures::future::join_all(checks).await {
        match verdict {
            Ok((rtt, unready)) => {
                owners.note(owner, Ok(rtt));
                owners.note_unready(owner, unready);
            }
            Err(why) => {
                eprintln!("broker-forward: {owner} is down: {why}");
                owners.note(owner, Err(why));
            }
        }
    }
    owners.save();
}

/// A lane-gh `ping` through `owner`'s pipe: its round trip when the broker answers `ok` within
/// [`HEALTH_BOUND`].
pub async fn check(owner: &str, daemon: &Path) -> Result<Duration, String> {
    check_ping(owner, daemon).await.map(|(rtt, _)| rtt)
}

/// [`check`], with the repos the broker's ping named not ready (`repos_unready`, hq#53032).
pub async fn check_ping(
    owner: &str,
    daemon: &Path,
) -> Result<(Duration, BTreeMap<String, String>), String> {
    check_ping_with(owner, daemon, false).await
}

pub async fn check_ping_with(
    owner: &str,
    daemon: &Path,
    fresh: bool,
) -> Result<(Duration, BTreeMap<String, String>), String> {
    let started = Instant::now();
    let ping = async {
        let mut pipe =
            open_pipe_with(owner, daemon, &[], fresh).await.map_err(|e| format!("{e:#}"))?;
        pipe.write_all(b"{\"op\":\"ping\",\"check_push\":false}\n")
            .await
            .map_err(|e| format!("send the ping: {e}"))?;
        let mut line = Vec::new();
        BufReader::new(&mut pipe)
            .read_until(b'\n', &mut line)
            .await
            .map_err(|e| format!("read the ping's answer: {e}"))?;
        let answer: Value = serde_json::from_slice(&line)
            .map_err(|_| "the broker's ping answer is not JSON (or it closed)".to_owned())?;
        if answer.get("ok") == Some(&Value::Bool(true)) {
            Ok(repos_unready(&answer))
        } else {
            let why = answer.get("error").and_then(Value::as_str).unwrap_or("not ok");
            // A `busy:` answer is the carrier's own refusal of this ping (its caller budget), read back
            // as the broker's word: the broker answered through the pipe, so it is up.
            if why.starts_with("busy:") {
                return Ok(BTreeMap::new());
            }
            Err(format!("the broker answered the ping: {why}"))
        }
    };
    match tokio::time::timeout(HEALTH_BOUND, ping).await {
        Ok(Ok(unready)) => Ok((started.elapsed(), unready)),
        Ok(Err(why)) => Err(why),
        Err(_) => Err(format!("no ping answer within {} s", HEALTH_BOUND.as_secs())),
    }
}

/// A ping answer's `repos_unready` (`{repo: why}`), empty when it has none.
fn repos_unready(answer: &Value) -> BTreeMap<String, String> {
    answer
        .get("repos_unready")
        .and_then(Value::as_object)
        .map(|m| {
            m.iter()
                .map(|(repo, why)| (repo.clone(), why.as_str().unwrap_or("not ready").to_owned()))
                .collect()
        })
        .unwrap_or_default()
}

/// The `repo` a lane-gh request names, read from its first line (the connection's early bytes).
pub(crate) fn request_repo(early: &[u8]) -> Option<String> {
    let line = early.split(|b| *b == b'\n').next()?;
    let request: Value = serde_json::from_slice(line).ok()?;
    request.get("repo")?.as_str().filter(|r| !r.is_empty()).map(str::to_owned)
}

/// A broker answer's verdict on its repo: `Some(Some(why))` when it says the broker holds no
/// store for it, `Some(None)` when it served it, `None` when the line says neither (not JSON, or
/// an error of another kind).
pub(crate) fn answer_verdict(line: &[u8]) -> Option<Option<String>> {
    let answer: Value = serde_json::from_slice(line).ok()?;
    if answer.get("ok") == Some(&Value::Bool(true)) {
        return Some(None);
    }
    let error = answer.get("error").and_then(Value::as_str)?;
    REPO_UNSERVED_MARKS.iter().any(|m| error.contains(m)).then(|| Some(error.to_owned()))
}

/// Listen at `socket`, replacing a stale socket file there (never any other kind of file).
fn bind(socket: &Path) -> Result<UnixListener> {
    use std::os::unix::fs::FileTypeExt;
    if let Some(dir) = socket.parent().filter(|d| !d.as_os_str().is_empty()) {
        crate::home_fs::create_dirs(dir).with_context(|| format!("create {}", dir.display()))?;
    }
    match std::fs::symlink_metadata(socket) {
        Ok(meta) if meta.file_type().is_socket() => {
            // bounded: this is a local AF_UNIX probe used only to distinguish a live listener from a stale inode.
            if std::os::unix::net::UnixStream::connect(socket).is_ok() {
                return Err(anyhow!("{} is already served", socket.display()));
            }
            crate::home_fs::remove_file(socket)
                .with_context(|| format!("remove stale {}", socket.display()))?;
        }
        Ok(_) => return Err(anyhow!("{} exists and is not a socket", socket.display())),
        Err(_) => {}
    }
    UnixListener::bind(socket).with_context(|| format!("listen at {}", socket.display()))
}

// Broker fallback: a lane machine whose carrier answers but whose inbound ssh does not has no
// way left for the broker's `ssh -R` forward, and every client there dials
// `~/.cache/lane-gh/broker.sock`. The daemon watches that socket and, once it has had no listener
// for two reads in a row, serves it itself over the carrier the machine dials out on, the same
// way the held forward does. It never takes a socket that accepts, flips no route default
// (`ssh -R` stays first: its prepare step's `rm -f` of the socket makes the daemon yield), and
// gates nothing on the progress ping: a dead socket is worse than an unchecked one (a ping can
// time out while calls through the same socket answer in about 0.2 s).

/// How often the fallback reads the broker socket.
pub const FALLBACK_EVERY: Duration = Duration::from_secs(30);
/// Reads in a row with no listener before the fallback takes the socket.
pub const FALLBACK_DEAD_READS: u32 = 2;
/// How often a served socket's path is read for the `ssh -R` forward taking it back.
pub const FALLBACK_YIELD_EVERY: Duration = Duration::from_secs(2);

/// `~/.cache/lane-gh/broker.sock`, the `ssh -R` socket every broker client on a lane machine dials.
pub fn broker_socket_path() -> PathBuf {
    held_socket_path().with_file_name("broker.sock")
}

/// What one read of a broker socket found.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SocketRead {
    /// Something accepts there: never touched.
    Listening,
    /// No file, or a socket no one listens on (ENOENT, ECONNREFUSED).
    Dead,
    /// Anything else (not a socket, no permission): left alone, and the count starts over.
    Other,
}

pub fn read_socket(socket: &Path) -> SocketRead {
    use std::os::unix::fs::FileTypeExt;
    match std::fs::symlink_metadata(socket) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => SocketRead::Dead,
        Err(_) => SocketRead::Other,
        Ok(meta) if !meta.file_type().is_socket() => SocketRead::Other,
        // bounded: this local AF_UNIX probe only checks whether the broker forward accepts.
        Ok(_) => match std::os::unix::net::UnixStream::connect(socket) {
            Ok(_) => SocketRead::Listening,
            Err(e) if e.kind() == std::io::ErrorKind::ConnectionRefused => SocketRead::Dead,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => SocketRead::Dead,
            Err(_) => SocketRead::Other,
        },
    }
}

/// The socket file's identity (device, inode), so a rebind by another process reads as gone.
fn socket_id(socket: &Path) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    std::fs::symlink_metadata(socket).ok().map(|m| (m.dev(), m.ino()))
}

/// Whether this machine is a lane-gh broker client (`lane-vm-bootstrap` made
/// `~/.cache/lane-gh/`): a person's Mac or a Cloud machine never runs the fallback.
pub fn is_broker_client(socket: &Path) -> bool {
    socket.parent().is_some_and(Path::is_dir)
}

/// The fallback's owners: `laneGhCarrier` when set, else what `advertised` returns (the peers
/// whose Register ticket names the `lane-gh-broker` service, freshest link first).
pub fn fallback_owners(
    configured: Option<&[String]>,
    advertised: &dyn Fn() -> Vec<String>,
) -> Vec<String> {
    match configured {
        Some(owners) if !owners.is_empty() => owners.to_vec(),
        _ => advertised(),
    }
}

/// Watch `socket` and serve it over the carrier while no one else does (module note above),
/// until `scope` ends. `owners` is read each time the socket is taken.
pub async fn fallback(
    socket: PathBuf,
    owners: Arc<dyn Fn() -> Vec<String> + Send + Sync>,
    daemon: PathBuf,
    records: Option<PathBuf>,
    every: Duration,
    yield_every: Duration,
) {
    let mut dead = 0u32;
    loop {
        match read_socket(&socket) {
            SocketRead::Dead => dead += 1,
            SocketRead::Listening | SocketRead::Other => dead = 0,
        }
        if dead >= FALLBACK_DEAD_READS {
            let names = owners();
            if names.is_empty() {
                tracing::debug!(
                    "lane-gh fallback: {} is dead and no owner is known",
                    socket.display()
                );
            } else if let Err(e) =
                serve_until_yield(&socket, &names, &daemon, records.clone(), yield_every).await
            {
                tracing::warn!("lane-gh fallback: {e:#}");
            } else {
                dead = 0;
            }
        }
        tokio::time::sleep(every).await;
    }
}

/// Bind `socket` and carry its connections to `owners` until the path no longer names the
/// socket bound here (the `ssh -R` forward's `rm -f` and rebind).
async fn serve_until_yield(
    socket: &Path,
    owners: &[String],
    daemon: &Path,
    records: Option<PathBuf>,
    yield_every: Duration,
) -> Result<()> {
    let listener = bind(socket)?;
    let ours = socket_id(socket).context("read the socket just bound")?;
    let owners = Arc::new(Owners::new(owners, records));
    tracing::info!(
        "lane-gh fallback: {} had no listener; serving it over the carrier to {}",
        socket.display(),
        owners.order().join(", then ")
    );
    let gone = async {
        loop {
            tokio::time::sleep(yield_every).await;
            if socket_id(socket) != Some(ours) {
                return;
            }
        }
    };
    tokio::select! {
        r = serve(listener, owners, daemon.to_path_buf()) => r?,
        () = gone => {}
    }
    tracing::info!("lane-gh fallback: {} was taken back; watching it again", socket.display());
    Ok(())
}

/// Start the fallback on a lane-gh broker client, once per daemon, unless `laneGhFallback` is
/// `false`. False when it does not run.
pub fn start_fallback(
    scope: &cmux_scope::Scope,
    enabled: Option<bool>,
    owners: Arc<dyn Fn() -> Vec<String> + Send + Sync>,
) -> bool {
    static STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    let socket = broker_socket_path();
    if enabled == Some(false) || !is_broker_client(&socket) {
        return false;
    }
    if STARTED.swap(true, std::sync::atomic::Ordering::SeqCst) {
        return false;
    }
    let daemon = crate::config::socket_path();
    let records = Some(records_file(&socket));
    scope.spawn_until_cancelled("lane-gh broker fallback", async move {
        fallback(socket, owners, daemon, records, FALLBACK_EVERY, FALLBACK_YIELD_EVERY).await;
    });
    true
}

/// The most of a connection's first bytes sent as a pipe's `early` bytes
/// (`HubCarrier::EARLY_BYTES`; the CLI builds without the `hub-carrier` feature).
const EARLY_BYTES: usize = 64 * 1024;
/// How long a connection's first bytes are waited for before its pipe opens without them: a
/// `lane-gh` call writes its request as soon as it connects.
// timeout: past it the pipe opens without early bytes; the connection is still carried.
const FIRST_BYTES_WAIT: std::time::Duration = std::time::Duration::from_millis(100);

/// Carry one client connection to the first owner whose pipe opens (module docs).
pub(crate) async fn carry_any(
    mut client: UnixStream,
    owners: &Owners,
    daemon: &Path,
) -> Result<()> {
    // Read once: a refused pipe never handed them to a broker, so the next owner gets the same.
    let early = first_bytes(&mut client).await;
    let mut refusals = Vec::new();
    // Whether every owner said no before any byte of the call reached a broker: only then is
    // "nothing was started" true. An open that timed out or lost its daemon mid-reply may have
    // handed the call on, and lane-gh's resume by rid is the right answer to that.
    let mut all_unsent = true;
    let repo = request_repo(&early);
    for owner in owners.order_for(repo.as_deref()) {
        let started = Instant::now();
        let opened = tokio::time::timeout(OPEN_BOUND, open_pipe(&owner, daemon, &early)).await;
        let mut pipe = match opened {
            Ok(Ok(pipe)) => {
                owners.note_open(&owner, started.elapsed());
                pipe
            }
            Ok(Err(e)) => {
                all_unsent &= e.downcast_ref::<Unsent>().is_some();
                let why = format!("{e:#}");
                owners.note(&owner, Err(why.clone()));
                refusals.push(why);
                continue;
            }
            Err(_) => {
                all_unsent = false;
                let why = format!("{owner}: no pipe within {} s", OPEN_BOUND.as_secs());
                owners.note(&owner, Err(why.clone()));
                refusals.push(why);
                continue;
            }
        };
        owners.carried(&owner);
        match &repo {
            Some(repo) => carry_watched(client, pipe, owners, &owner, repo).await,
            None => {
                tokio::io::copy_bidirectional(&mut client, &mut pipe).await.ok();
            }
        }
        return Ok(());
    }
    let why = refusals.join("; ");
    if all_unsent && !refusals.is_empty() {
        // Nothing reached a broker: say so in the busy shape lane-gh asks again on, instead of a
        // closed socket. Closed, lane-gh read it as a dropped answer, asked for it by rid six
        // times and gave up with "[Errno 32] Broken pipe; it may have run" while the owners'
        // daemon restarted (2026-12-06 16:27-16:41Z).
        answer_unsent(&mut client, &why).await;
    }
    Err(anyhow!("no owner's broker reachable: {why}"))
}

/// Carry a call on `repo` both ways, reading the broker's first answer line on its way to the
/// client: one that says the broker holds no store for the repo marks `owner` for it before the
/// client reads it, so the client's retry (lane-gh fails over on it) is carried elsewhere.
async fn carry_watched(
    client: UnixStream,
    pipe: UnixStream,
    owners: &Owners,
    owner: &str,
    repo: &str,
) {
    use tokio::io::AsyncReadExt;
    let (mut client_read, mut client_write) = client.into_split();
    let (mut pipe_read, mut pipe_write) = pipe.into_split();
    let up = async {
        let _ = tokio::io::copy(&mut client_read, &mut pipe_write).await;
        let _ = pipe_write.shutdown().await;
    };
    let down = async {
        let mut buf = vec![0u8; 64 * 1024];
        let mut head: Vec<u8> = Vec::new();
        let mut judged = false;
        loop {
            let n = match pipe_read.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            if !judged {
                let room = ANSWER_SNIFF_BYTES.saturating_sub(head.len());
                head.extend_from_slice(&buf[..n.min(room)]);
                if let Some(end) = head.iter().position(|b| *b == b'\n') {
                    judged = true;
                    if let Some(verdict) = answer_verdict(&head[..end]) {
                        owners.note_answer(owner, repo, verdict.as_deref());
                        owners.save();
                    }
                } else if head.len() >= ANSWER_SNIFF_BYTES {
                    judged = true;
                }
            }
            if client_write.write_all(&buf[..n]).await.is_err() {
                break;
            }
        }
        let _ = client_write.shutdown().await;
    };
    tokio::join!(up, down);
}

/// The marker on an [`open_pipe`] error after which no byte of the call reached a broker: this
/// machine's daemon was not listening, or it answered the open with a refusal.
#[derive(Debug)]
struct Unsent;

impl std::fmt::Display for Unsent {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("not sent")
    }
}

/// The most of a refused client's request read after its answer, and for how long, so a client
/// still writing a long request finishes its write and reads the answer instead of a broken pipe.
const UNSENT_DRAIN_BYTES: usize = 16 << 20;
// timeout: a client reads the answer as soon as its write ends; one that never stops writing
// holds this task no longer than this.
const UNSENT_DRAIN_WAIT: Duration = Duration::from_secs(2);

/// Answer a call no owner took: one busy line (`busy: ...; nothing was started, retry after 2s`,
/// what lane-gh's `busy_answer` retries), then the rest of its request read and dropped.
async fn answer_unsent(client: &mut UnixStream, why: &str) {
    use tokio::io::AsyncReadExt;
    let why: String = why.chars().take(500).collect();
    let mut line = json!({
        "ok": false,
        "error": format!(
            "busy: no owner's lane-gh broker took the call from this machine ({why}); \
             nothing was started, retry after 2s"
        ),
        "retry_after": 2,
    })
    .to_string();
    line.push('\n');
    if client.write_all(line.as_bytes()).await.is_err() {
        return;
    }
    let _ = client.shutdown().await;
    let drain = async {
        let mut buf = vec![0u8; 64 * 1024];
        let mut read = 0usize;
        while read < UNSENT_DRAIN_BYTES {
            match client.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => read += n,
            }
        }
    };
    let _ = tokio::time::timeout(UNSENT_DRAIN_WAIT, drain).await;
}

/// What the client sent first, within [`FIRST_BYTES_WAIT`] (empty when it sent nothing yet or
/// closed: the pipe then opens without early bytes and carries whatever comes).
async fn first_bytes(client: &mut UnixStream) -> Vec<u8> {
    use tokio::io::AsyncReadExt;
    let mut early = vec![0u8; EARLY_BYTES];
    let n = match tokio::time::timeout(FIRST_BYTES_WAIT, client.read(&mut early)).await {
        Ok(Ok(n)) => n,
        _ => 0,
    };
    early.truncate(n);
    early
}

/// A `remote.pipe` to `owner`'s lane-gh broker on the daemon at `daemon`, past its reply line,
/// whose stream starts with `early`, sent with the request so the daemon puts them behind the
/// stream's OPEN.
pub(crate) async fn open_pipe(owner: &str, daemon: &Path, early: &[u8]) -> Result<UnixStream> {
    open_pipe_with(owner, daemon, early, false).await
}

/// [`open_pipe`]; `fresh` has the daemon cut its kept circuit to `owner` first (`fresh: true`).
pub(crate) async fn open_pipe_with(
    owner: &str,
    daemon: &Path,
    early: &[u8],
    fresh: bool,
) -> Result<UnixStream> {
    if let Some(path) = direct_owner(owner) {
        return open_direct(path, early).await;
    }
    // bounded: every caller wraps this local daemon connect in HEALTH_BOUND or OPEN_BOUND.
    let mut stream = UnixStream::connect(daemon)
        .await
        .with_context(|| format!("this machine's daemon at {}", daemon.display()))
        .context(Unsent)?;
    // `hub_carrier::LANE_GH_BROKER_SERVICE`; the CLI builds without the `hub-carrier` feature.
    let mut params = json!({"machine": owner, "service": "lane-gh-broker"});
    if !early.is_empty() {
        params["early"] = early.len().into();
    }
    if let (true, Some(object)) = (fresh, params.as_object_mut()) {
        object.insert("fresh".to_owned(), true.into());
    }
    let request = Message::request(1, method::MUX_REMOTE_PIPE, params);
    // One write: the request line and its early bytes reach the daemon together.
    let mut out = request.to_line().into_bytes();
    out.extend_from_slice(early);
    stream.write_all(&out).await?;
    // One line, read a byte at a time so no carried byte is buffered away.
    let mut line = Vec::new();
    let mut reader = BufReader::with_capacity(1, &mut stream);
    reader.read_until(b'\n', &mut line).await?;
    let reply: Value = serde_json::from_slice(&line).context("the daemon's remote.pipe reply")?;
    if let Some(error) = reply.get("error") {
        let message = error.get("message").and_then(Value::as_str).unwrap_or("refused");
        let reason = error.pointer("/data/reason").and_then(Value::as_str).unwrap_or("");
        return Err(anyhow!("{owner}'s lane-gh broker: {message} ({reason})").context(Unsent));
    }
    Ok(stream)
}

/// An owner named by an absolute socket path: a socket on this machine that reaches the broker
/// itself, such as the home broker's `ssh -R` forward. Leo, 2026-12-10: "if ssh is up then ok they
/// can communicate" and "we shouldnt need tailnet policiy for these". A Mac whose tailnet port to
/// its home broker is closed by policy still takes the broker's inbound ssh, so the broker's
/// `ssh -R` socket is one more owner here, checked, ranked by round trip and failed over like the
/// carrier's; over ssh the round trip measured below the relay's on every Mac tried.
pub(crate) fn direct_owner(owner: &str) -> Option<&Path> {
    owner.starts_with('/').then(|| Path::new(owner))
}

/// A direct owner's stream, its `early` bytes sent. Nothing listening (the ssh session ended) is
/// [`Unsent`]: no byte reached a broker, so the next owner gets the call.
async fn open_direct(path: &Path, early: &[u8]) -> Result<UnixStream> {
    let mut stream = UnixStream::connect(path)
        .await
        .with_context(|| format!("the direct broker socket {}", path.display()))
        .context(Unsent)?;
    if !early.is_empty() {
        stream.write_all(early).await?;
    }
    Ok(stream)
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_broker_forward_tests.rs"]
mod tests;

//! Daemon side of the mesh relay (`mesh.rs`); [`start_configured`] runs it when config.json
//! names a hub (`meshRelay`, `mesh_http.rs`). Unresolved sends: `mesh_send.rs`.
//!
//! Heartbeat: `Hub::mesh_rows` every `heartbeat_every`, or a third of the row TTL if sooner
//! (≥ `min_poll_gap`). Its reply names `daemonId`; the inbox waits for it. Stop sends one
//! empty beat (≤5 s) so the book drops our rows at once.
//!
//! Inbox: long-polls `inbox_wait`, ≥ `min_poll_gap` apart even on instant answers; each
//! message on its own task, ≤ `max_in_flight`, none started twice.
//!
//! Failures back off `backoff_first`→`backoff_cap` (or longer `retryAfterSeconds`), logging
//! first failure and recovery. A hub refusal stops both loops. Loops end on [`MeshRelay`]
//! stop/drop or daemon stop; unacked deliveries return by lease.
//!
//! Delivery is a send (`outbox.rs` `attempt_once`) on an `Origin::Peer` connection: no peer,
//! peer state or host suggestion. Only our sessions take it ([`Hub::mesh_target`]); peer
//! names are refused. Prompt id = message id with `resend`, so a re-lease replays the first
//! run (`hub/prompt_ledger.rs`). Chats moved away forward via the hub (`forward_moved`).

use super::mesh_send::forward_key;
use super::*;
use crate::mesh::{Ack, Backoff, Heartbeat, HubError, InMessage, Kind, MeshHub, Mode, StartWork};
use crate::mesh_http::MeshControlFrom;
use crate::prompt_provenance::RelaySender;
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Weak;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, watch};

#[path = "mesh_control_ledger.rs"]
mod control_ledger;
use control_ledger::{Claim, ControlLedger};

/// A read of a session through the hub, both sides (`mesh_read.rs`).
#[path = "mesh_read.rs"]
pub(crate) mod read;

/// The loops' timings.
#[derive(Debug, Clone)]
pub struct RelayOptions {
    /// The longest time between two heartbeats.
    pub heartbeat_every: Duration,
    /// How long one inbox call waits for a message.
    pub inbox_wait: Duration,
    /// The least time between the starts of two inbox calls.
    pub min_poll_gap: Duration,
    pub backoff_first: Duration,
    pub backoff_cap: Duration,
    /// Retry wait after a 401/403. Refusals pass (deploy, proxy, token rotation), so never
    /// end the relay.
    pub refused_retry: Duration,
    /// Sends and starts running at once; the inbox waits for one to end past it.
    pub max_in_flight: usize,
    /// Read slots, apart from hung sends.
    pub max_reads_in_flight: usize,
    /// Send/start bound, then unacked.
    pub delivery_bound: Duration,
    /// A read holds its slot at most this long, then answers a retryable error.
    pub read_bound: Duration,
    /// Run when heartbeats recover (`cli/cloud_join/self_capabilities.rs`).
    pub on_reconnect: Option<fn()>,
    /// Joined capacity cadence; `joined_capacity.rs`.
    pub capacity_every: Option<Duration>,
}

impl Default for RelayOptions {
    fn default() -> Self {
        Self {
            heartbeat_every: Duration::from_secs(30),
            inbox_wait: Duration::from_secs(25),
            min_poll_gap: Duration::from_secs(1),
            backoff_first: Duration::from_secs(1),
            backoff_cap: Duration::from_secs(60),
            refused_retry: Duration::from_secs(60),
            max_in_flight: 32,
            max_reads_in_flight: 16,
            delivery_bound: Duration::from_secs(90),
            read_bound: Duration::from_secs(45),
            on_reconnect: None,
            capacity_every: None,
        }
    }
}

/// Dropping it stops it without waiting.
pub struct MeshRelay {
    stop: Arc<watch::Sender<bool>>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl MeshRelay {
    pub fn start(
        hub: &Arc<Hub>,
        client: Arc<dyn MeshHub>,
        control: Arc<dyn ControlHook>,
        options: RelayOptions,
    ) -> Self {
        let (stop, stopped) = watch::channel(false);
        let stop = Arc::new(stop);
        let options = Arc::new(options);
        // Our hub id from the heartbeat reply; the inbox waits for it to know its messages.
        let (daemon, own) = watch::channel(None);
        let refusals = Arc::new(Refusals::default());
        let beat = Arc::new(Beat::new());
        // For `Hub::list_on_mesh_now`.
        *hub.mesh_beat.lock_or_recover() = Arc::downgrade(&beat);
        let beats = heartbeats(
            Arc::downgrade(hub),
            client.clone(),
            options.clone(),
            daemon,
            beat.clone(),
            refusals.clone(),
            stopped.clone(),
        );
        // Capacity reports ride the heartbeat task; end with it.
        let reports = options.capacity_every.map(|every| {
            capacity_reports(
                Arc::downgrade(hub),
                client.clone(),
                options.clone(),
                every,
                stopped.clone(),
            )
        });
        let beats = async move {
            tokio::join!(beats, async {
                if let Some(reports) = reports {
                    reports.await;
                }
            });
        };
        let inbox =
            inbox(Arc::downgrade(hub), client, control, options, own, beat, refusals, stopped);
        let tasks = vec![tokio::spawn(beats), tokio::spawn(inbox)];
        Self { stop, tasks }
    }

    /// Loops ended; a hub refusal only pauses them.
    pub fn is_finished(&self) -> bool {
        self.tasks.iter().all(tokio::task::JoinHandle::is_finished)
    }

    /// Stop both loops and wait for them: the last heartbeat is sent.
    pub async fn stop(mut self) {
        let _ = self.stop.send(true);
        for task in std::mem::take(&mut self.tasks) {
            let _ = task.await;
        }
    }
}

impl Drop for MeshRelay {
    fn drop(&mut self) {
        let _ = self.stop.send(true);
    }
}

/// Resolves once the relay is stopped or its handle dropped.
async fn stopped(stop: &mut watch::Receiver<bool>) {
    while !*stop.borrow_and_update() {
        if stop.changed().await.is_err() {
            return;
        }
    }
}

/// Whether the daemon is stopping, or its hub gone.
fn hub_ended(hub: &Weak<Hub>) -> bool {
    hub.upgrade().is_none_or(|hub| hub.is_stopping())
}

/// Stopping-flag poll: a signal or `shutdown_all` skips `Hub::shutdown`.
const STOPPING_RECHECK: Duration = Duration::from_secs(1);

/// Resolves on stop/drop, `shutdown` (registered before reading the flag), the flag, or
/// hub gone.
async fn ended(stop: &mut watch::Receiver<bool>, hub: &Weak<Hub>) {
    let Some(hub) = hub.upgrade() else { return };
    let shutdown = hub.shutdown.notified();
    tokio::pin!(shutdown);
    shutdown.as_mut().enable();
    let mut recheck = tokio::time::interval(STOPPING_RECHECK);
    recheck.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        if hub.is_stopping() {
            return;
        }
        tokio::select! {
            () = stopped(stop) => return,
            () = &mut shutdown => return,
            _ = recheck.tick() => {}
        }
    }
}

/// Waits for startup unless stopped.
async fn started(hub: &Weak<Hub>, stop: &mut watch::Receiver<bool>) -> bool {
    let Some(strong) = hub.upgrade() else { return false };
    tokio::select! {
        () = strong.wait_startup() => true,
        () = ended(stop, hub) => false,
    }
}

/// Starts the configured relay; its client becomes `Hub::mesh`. None if absent/unusable.
pub async fn start_configured(hub: &Arc<Hub>) -> Option<MeshRelay> {
    let config = hub.config.read().await.mesh_relay.clone()?;
    let joined = config.credential.as_deref() == Some("join");
    let client: Arc<dyn MeshHub> = match crate::mesh_http::HttpHub::new(&config) {
        Ok(client) => Arc::new(client),
        Err(e) => {
            tracing::warn!("mesh relay off: {e}");
            return None;
        }
    };
    // Replaces a client a leave left, if one did: a re-enroll may name another hub.
    hub.mesh.set(client.clone());
    // The origin only (no user, password or query is accepted in the URL).
    let shown = config.shown();
    tracing::info!("mesh relay: on, through {shown}");
    let ledger = hub.store.handoff_dir().map(|dir| dir.join("mesh-controls.json"));
    // An old join's `sameUser` entry (no `maxPolicy`, untouched) runs as a join now writes it
    // (`MeshControlFrom::same_user`, approve-all), as `host join --status` would. Else old lane VMs
    // kept the `ask` cap and refused `--policy approve-all` starts (2026-11-25).
    let mut control_from = config.control_from;
    if joined {
        crate::mesh_relay_config::upgrade_join_entries(&mut control_from);
    }
    let control = Arc::new(
        MeshControlHook::new(control_from, ledger)
            .with_own_user(Arc::new(crate::cli::cloud_join::machine_user_id)),
    );
    // Old joins state capabilities on reconnect.
    let on_reconnect =
        joined.then_some(crate::cli::cloud_join::state_capabilities_on_reconnect as fn());
    // A joined machine is capacity for its team's placement (RFD 0004 step 3).
    let capacity_every = joined.then_some(super::joined_capacity::EVERY);
    let options = RelayOptions { on_reconnect, capacity_every, ..RelayOptions::default() };
    Some(MeshRelay::start(hub, client, control, options))
}

/// Next backoff, or the hub's if longer.
fn after_failure(backoff: &mut Backoff, e: &HubError) -> Duration {
    backoff.next_wait().max(e.retry_after.unwrap_or_default())
}

/// Hub takes under 30 beats a minute.
const HEARTBEAT_FLOOR: Duration = Duration::from_millis(2500);

/// [`HEARTBEAT_FLOOR`]'s 24/min as a budget: a requested beat goes at once while the minute
/// has room. The floor added 0-2.5 s to every move's freeze (probe 2026-11-28 12:25Z: p95
/// 2066 of 2084 ms).
const HEARTBEAT_BUDGET: usize = 24;
const HEARTBEAT_WINDOW: Duration = Duration::from_secs(60);

/// Beat times in the window, for the budget.
#[derive(Default)]
struct BeatBudget(std::collections::VecDeque<tokio::time::Instant>);

impl BeatBudget {
    fn sent(&mut self, at: tokio::time::Instant) {
        while self.0.front().is_some_and(|t| at.saturating_duration_since(*t) >= HEARTBEAT_WINDOW) {
            self.0.pop_front();
        }
        self.0.push_back(at);
        while self.0.len() > HEARTBEAT_BUDGET {
            self.0.pop_front();
        }
    }

    /// The soonest the next heartbeat keeps the last minute within the budget.
    fn ready_at(&self, now: tokio::time::Instant) -> tokio::time::Instant {
        match self.0.len().checked_sub(HEARTBEAT_BUDGET).and_then(|i| self.0.get(i)) {
            Some(oldest) => (*oldest + HEARTBEAT_WINDOW).max(now),
            None => now,
        }
    }
}

fn heartbeat_wait(options: &RelayOptions, ttl_seconds: u64) -> Duration {
    let third = Duration::from_millis(ttl_seconds.saturating_mul(1000) / 3);
    if third.is_zero() { options.heartbeat_every } else { third.min(options.heartbeat_every) }
}

/// Loads this person's machines from the address book within `budget`; kept on failure.
async fn read_book(
    hub: &Weak<Hub>,
    client: &dyn MeshHub,
    own_daemon: Option<&str>,
    budget: Duration,
) {
    let Some(own_user) = crate::cli::cloud_join::machine_user_id() else {
        return;
    };
    let book = match tokio::time::timeout(budget, client.sessions()).await {
        Ok(Ok(book)) => book,
        failed => {
            // Mark stale so a miss isn't "unlisted" (`Hub::resolve_hub_machine`).
            #[cfg(feature = "hub-carrier")]
            if let Some(hub) = hub.upgrade() {
                let why = match failed {
                    Ok(Err(e)) => e.to_string(),
                    _ => "the hub did not answer the machine list in time".to_owned(),
                };
                hub.set_mesh_hub_failure(Some(why));
            }
            #[cfg(not(feature = "hub-carrier"))]
            drop(failed);
            return;
        }
    };
    if let Some(hub) = hub.upgrade() {
        // RFD 0170: also feeds the team directory.
        if let Some(team) = crate::machine_record::machine_credential()
            .ok()
            .flatten()
            .map(|c| c.team_id)
            .filter(|t| !t.is_empty())
        {
            hub.apply_team_book(&team, Some(&own_user), &book);
        }
        hub.apply_mesh_book(book, &own_user, own_daemon);
    }
}

/// How long a start's ack waits for the heartbeat that lists its new session.
// timeout: then acks unlisted; never fails.
const START_LISTED_WAIT: Duration = Duration::from_secs(5);

/// On-demand beat: a hub start acks once a beat lists the session; the hub routes only
/// listed names (`mesh.unknown_recipient`), and the timer took up to 30 s.
pub(crate) struct Beat {
    nudge: tokio::sync::Notify,
    /// Requests; a beat covers earlier ones.
    asked: std::sync::atomic::AtomicU64,
    /// The last request a heartbeat the hub took covered.
    listed: watch::Sender<u64>,
}

impl Beat {
    fn new() -> Self {
        Self {
            nudge: tokio::sync::Notify::new(),
            asked: Default::default(),
            listed: watch::channel(0).0,
        }
    }

    /// Beat now per [`HEARTBEAT_BUDGET`]; wait ≤ `within`.
    pub(crate) async fn now(&self, within: Duration) {
        let want = self.asked.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
        let mut listed = self.listed.subscribe();
        self.nudge.notify_one();
        let _ = tokio::time::timeout(within, listed.wait_for(|n| *n >= want)).await;
    }

    /// The requests a heartbeat reading the sessions now covers.
    fn covers(&self) -> u64 {
        self.asked.load(std::sync::atomic::Ordering::SeqCst)
    }

    fn taken(&self, covered: u64) {
        self.listed.send_if_modified(|n| {
            let newer = covered > *n;
            if newer {
                *n = covered;
            }
            newer
        });
    }
}

/// Current hub refusals. A refused beat pauses the inbox; a refused inbox empties beats.
/// Both retry after `refused_retry`.
#[derive(Default)]
struct Refusals {
    heartbeat: AtomicBool,
    inbox: AtomicBool,
}

/// Logs a refusal when it starts, and says how the loop goes on.
fn log_refused(what: &str, e: &HubError, retry: Duration) {
    let revoked = matches!(e.code.as_deref(), Some("machine.revoked" | "mesh.unauthorized"));
    let hint = if revoked { "; if this machine was revoked, run machine add again" } else { "" };
    tracing::error!(
        "mesh relay: the hub refused this daemon's {what} ({e}){hint}; trying again every {}s",
        retry.as_secs()
    );
}

async fn heartbeats(
    hub: Weak<Hub>,
    client: Arc<dyn MeshHub>,
    options: Arc<RelayOptions>,
    daemon: watch::Sender<Option<String>>,
    beat: Arc<Beat>,
    refusals: Arc<Refusals>,
    mut stop: watch::Receiver<bool>,
) {
    if !started(&hub, &mut stop).await {
        return;
    }
    // Joined name: same host names stay apart.
    let host = crate::pairing::mesh_host();
    let mut backoff = Backoff::new(options.backoff_first, options.backoff_cap);
    let mut failing = false;
    // Requested beats reuse the last health reading; a fresh one can take 3 s in a freeze.
    let mut last_health: Option<serde_json::Value> = None;
    let mut last_covered = 0u64;
    let mut budget = BeatBudget::default();
    loop {
        if hub_ended(&hub) {
            break;
        }
        let began = tokio::time::Instant::now();
        budget.sent(began);
        let covered = beat.covers();
        let requested = std::mem::replace(&mut last_covered, covered) < covered;
        let sessions = match hub.upgrade() {
            Some(_) if refusals.inbox.load(Ordering::SeqCst) => Vec::new(),
            Some(hub) => hub.mesh_rows().await,
            None => break,
        };
        let health = match hub.upgrade() {
            Some(_) if requested && last_health.is_some() => last_health.clone(),
            Some(hub) => {
                // timeout: slow readings are left off.
                let reading = tokio::time::timeout(
                    Duration::from_secs(3),
                    super::peer_status::host_health(&hub, crate::conn_origin::Origin::Peer),
                )
                .await
                .ok();
                let health = reading
                    .map(|r| crate::peer::health::wire(&r))
                    .filter(|w| w.as_object().is_some_and(|o| !o.is_empty()));
                if health.is_some() {
                    last_health.clone_from(&health);
                }
                health
            }
            None => break,
        };
        let listing = Heartbeat { host: host.clone(), sessions, leaving: false, health };
        let mut taken = false;
        let wait = tokio::select! {
            r = client.heartbeat(&listing) => match r {
                Ok(reply) => {
                    beat.taken(covered);
                    taken = true;
                    // Both read: a refused heartbeat ends as a failed one does.
                    if std::mem::take(&mut failing) | refusals.heartbeat.swap(false, Ordering::SeqCst) {
                        tracing::info!("mesh relay: the hub takes heartbeats again");
                        if let Some(on_reconnect) = options.on_reconnect {
                            on_reconnect();
                        }
                    }
                    backoff.reset();
                    if !reply.daemon_id.is_empty() {
                        daemon.send_if_modified(|d| {
                            let new = d.as_deref() != Some(reply.daemon_id.as_str());
                            if new {
                                *d = Some(reply.daemon_id.clone());
                            }
                            new
                        });
                    }
                    heartbeat_wait(&options, reply.ttl_seconds)
                }
                Err(e) if e.ends_relay() => {
                    if !refusals.heartbeat.swap(true, Ordering::SeqCst) {
                        log_refused("heartbeat", &e, options.refused_retry);
                        if let Some(hub) = hub.upgrade() {
                            #[cfg(feature = "hub-carrier")]
                            hub.set_mesh_book_machines(Default::default());
                            hub.set_mesh_book(Default::default(), Vec::new());
                        }
                    }
                    backoff.reset();
                    options.refused_retry
                }
                Err(e) => {
                    if !std::mem::replace(&mut failing, true) {
                        tracing::warn!("mesh relay: heartbeat failed ({e}); retrying with backoff");
                    }
                    #[cfg(feature = "hub-carrier")]
                    if let Some(hub) = hub.upgrade() {
                        hub.set_mesh_hub_failure(Some(e.to_string()));
                    }
                    after_failure(&mut backoff, &e)
                }
            },
            () = ended(&mut stop, &hub) => break,
        };
        let floor = HEARTBEAT_FLOOR.max(options.min_poll_gap);
        let wait = wait.max(floor);
        // Nudges: at once within budget, not in backoff.
        let nudged = async {
            if !taken {
                return std::future::pending().await;
            }
            beat.nudge.notified().await;
            tokio::time::sleep_until(budget.ready_at(tokio::time::Instant::now())).await;
        };
        let read_receipts = async {
            if let Some(hub) = hub.upgrade() {
                // timeout: receipts not flushed by then go with a later heartbeat.
                let budget = wait.min(Duration::from_secs(5));
                let _ = tokio::time::timeout(budget, hub.flush_team_read_receipts(client.as_ref()))
                    .await;
            }
        };
        // One book read per taken beat (`hub/mesh_book.rs`).
        let own_daemon = daemon.borrow().clone();
        let book = async {
            if taken {
                let budget = wait.min(Duration::from_secs(5));
                read_book(&hub, client.as_ref(), own_daemon.as_deref(), budget).await;
            }
            std::future::pending::<()>().await
        };
        // A request cuts the pause; receipts go later.
        tokio::select! {
            () = async { tokio::join!(tokio::time::sleep(wait), read_receipts); } => {}
            () = nudged => {}
            // The book read never holds back a heartbeat: dropped once the pause ends.
            () = book => {}
            () = ended(&mut stop, &hub) => break,
        }
    }
    if let Some(hub) = hub.upgrade() {
        #[cfg(feature = "hub-carrier")]
        hub.set_mesh_book_machines(Default::default());
        hub.set_mesh_book(Default::default(), Vec::new());
    }
    let last = Heartbeat { host, sessions: Vec::new(), leaving: true, health: None };
    // timeout: the leaving heartbeat is best effort; the relay must still end.
    let _ = tokio::time::timeout(Duration::from_secs(5), client.heartbeat(&last)).await;
}

/// Capacity every `every` (`joined_capacity.rs`). Refusals log once, retry each
/// [`super::joined_capacity::REFUSED_RETRY`], never pause the relay. Hub drops it 2 min after.
async fn capacity_reports(
    hub: Weak<Hub>,
    client: Arc<dyn MeshHub>,
    options: Arc<RelayOptions>,
    every: Duration,
    mut stop: watch::Receiver<bool>,
) {
    use super::joined_capacity::{REFUSED_RETRY, capacity_now};
    if !started(&hub, &mut stop).await {
        return;
    }
    let host = crate::pairing::machine_name();
    let mut backoff = Backoff::new(options.backoff_first, options.backoff_cap);
    let (mut failing, mut refused) = (false, false);
    loop {
        let report = match hub.upgrade() {
            Some(hub) if !hub.is_stopping() => capacity_now(&hub, &host).await,
            _ => break,
        };
        let Some(report) = report else {
            tracing::info!("joined capacity: this platform reports none");
            return;
        };
        let wait = tokio::select! {
            r = client.capacity(&report) => match r {
                Ok(()) => {
                    if std::mem::take(&mut failing) | std::mem::take(&mut refused) {
                        tracing::info!("joined capacity: the hub takes reports again");
                    }
                    backoff.reset();
                    every
                }
                Err(e) if e.refused && e.retry_after.is_none() => {
                    if !std::mem::replace(&mut refused, true) {
                        tracing::warn!(
                            "joined capacity: the hub refused the report ({e}); asking again every {}s",
                            REFUSED_RETRY.as_secs()
                        );
                    }
                    backoff.reset();
                    REFUSED_RETRY.max(every)
                }
                Err(e) => {
                    if !std::mem::replace(&mut failing, true) {
                        tracing::warn!("joined capacity: report failed ({e}); retrying with backoff");
                    }
                    after_failure(&mut backoff, &e).min(every).max(options.min_poll_gap)
                }
            },
            () = ended(&mut stop, &hub) => break,
        };
        tokio::select! {
            () = tokio::time::sleep(wait) => {}
            () = ended(&mut stop, &hub) => break,
        }
    }
}

async fn inbox(
    hub: Weak<Hub>,
    client: Arc<dyn MeshHub>,
    control: Arc<dyn ControlHook>,
    options: Arc<RelayOptions>,
    mut own: watch::Receiver<Option<String>>,
    beat: Arc<Beat>,
    refusals: Arc<Refusals>,
    mut stop: watch::Receiver<bool>,
) {
    let mut backoff = Backoff::new(options.backoff_first, options.backoff_cap);
    let mut failing = false;
    let mut skipped = false;
    if !started(&hub, &mut stop).await {
        return;
    }
    // Not before the hub has named this daemon (its first heartbeat reply).
    tokio::select! {
        r = own.wait_for(Option::is_some) => if r.is_err() { return },
        () = ended(&mut stop, &hub) => return,
    }
    let mut deliveries = tokio::task::JoinSet::new();
    let mut reads = tokio::task::JoinSet::new();
    let in_flight: Arc<StdMutex<HashSet<String>>> = Arc::default();
    loop {
        while deliveries.try_join_next().is_some() {}
        while reads.try_join_next().is_some() {}
        let other_room = options.max_in_flight.max(1).saturating_sub(deliveries.len());
        let read_room = options.max_reads_in_flight.max(1).saturating_sub(reads.len());
        if other_room + read_room == 0 {
            tokio::select! {
                _ = deliveries.join_next() => continue,
                _ = reads.join_next() => continue,
                () = ended(&mut stop, &hub) => break,
            }
        }
        if hub_ended(&hub) {
            break;
        }
        // Heartbeats refused: inbox waits too.
        if refusals.heartbeat.load(Ordering::SeqCst) {
            tokio::select! {
                () = tokio::time::sleep(options.refused_retry) => continue,
                () = ended(&mut stop, &hub) => break,
            }
        }
        let started = Instant::now();
        // Only as many as it can deliver now: a leased message waits for its ack.
        let room = other_room + read_room;
        let polled = tokio::select! {
            r = client.inbox(options.inbox_wait, room) => r,
            () = ended(&mut stop, &hub) => break,
        };
        let wait = match polled {
            Ok(messages) => {
                if refusals.inbox.swap(false, Ordering::SeqCst) {
                    tracing::info!("mesh relay: the hub takes this daemon's inbox again");
                    failing = false;
                    // The sessions here are listed again now, not at the next heartbeat.
                    beat.nudge.notify_one();
                } else if std::mem::take(&mut failing) {
                    tracing::info!("mesh relay: the hub's inbox answers again");
                }
                backoff.reset();
                for message in messages {
                    // Malformed ids are skipped, logged once; the lease returns them.
                    if !crate::mesh::is_message_id(&message.message_id) {
                        if !std::mem::replace(&mut skipped, true) {
                            tracing::warn!("mesh relay: skipped a message whose id is malformed");
                        }
                        continue;
                    }
                    // Reads have own slots; when full, left unacked for lease.
                    let is_read =
                        message.kind == Kind::Control && message.op.as_deref() == Some("read");
                    let (pool, max, bound) = if is_read {
                        (&mut reads, options.max_reads_in_flight, options.read_bound)
                    } else {
                        (&mut deliveries, options.max_in_flight, options.delivery_bound)
                    };
                    if pool.len() >= max.max(1) {
                        continue;
                    }
                    if !in_flight.lock_or_recover().insert(message.message_id.clone()) {
                        continue;
                    }
                    let Some(hub) = hub.upgrade() else { return };
                    hub.outbox.note_relay_lease(message.attempt);
                    let (client, control, in_flight, beat) =
                        (client.clone(), control.clone(), in_flight.clone(), beat.clone());
                    let own_id = own.borrow().clone();
                    pool.spawn(delivery::run(
                        hub, message, control, own_id, client, beat, in_flight, bound, is_read,
                    ));
                }
                options.min_poll_gap.saturating_sub(started.elapsed())
            }
            Err(e) if e.ends_relay() => {
                if !refusals.inbox.swap(true, Ordering::SeqCst) {
                    log_refused("inbox", &e, options.refused_retry);
                    // The address book drops the sessions here now.
                    beat.nudge.notify_one();
                }
                backoff.reset();
                options.refused_retry
            }
            Err(e) => {
                if !std::mem::replace(&mut failing, true) {
                    tracing::warn!("mesh relay: inbox failed ({e}); retrying with backoff");
                }
                // Never sooner than the poll floor: the backoff's jitter only shortens a wait.
                let floor = options.min_poll_gap.saturating_sub(started.elapsed());
                after_failure(&mut backoff, &e).max(floor)
            }
        };
        if !wait.is_zero() {
            tokio::select! {
                () = tokio::time::sleep(wait) => {}
                () = ended(&mut stop, &hub) => break,
            }
        }
    }
}

/// Relayed reads' connection: a proven peer's.
pub fn relay_connection(hub: &Arc<Hub>) -> (mpsc::Sender<String>, mpsc::Receiver<String>) {
    relay_connection_as(hub, ConnAuth::PeerToken)
}

/// `Origin::Peer` connection with `auth` ([`control_auth`]).
fn relay_connection_as(
    hub: &Arc<Hub>,
    auth: ConnAuth,
) -> (mpsc::Sender<String>, mpsc::Receiver<String>) {
    let (in_tx, in_rx) = mpsc::channel(16);
    let (out_tx, out_rx) = mpsc::channel(1024);
    tokio::spawn(serve_connection_authed(hub.clone(), in_rx, out_tx, Origin::Peer, auth));
    (in_tx, out_rx)
}

/// `approve-all` (`mesh_relay_config::control_cap`) is owner control (cmux#50026); else
/// `ConnAuth::MeshControl`, asking.
fn control_auth(cap: crate::config::PermissionPolicy) -> ConnAuth {
    if cap == crate::config::PermissionPolicy::ApproveAll {
        ConnAuth::PeerToken
    } else {
        ConnAuth::MeshControl
    }
}

/// Caps a relayed start's `policy`/`_meta.acpmux.policy` at `cap`; none stays none and
/// settles to `ask` (`remote_guard::web_starts_asking`).
fn capped_start(
    mut params: serde_json::Value,
    cap: crate::config::PermissionPolicy,
) -> serde_json::Value {
    use crate::mesh_relay_config::policy_reach;
    let over = |value: Option<&serde_json::Value>| {
        value.filter(|v| !v.is_null()).is_some_and(|v| {
            // A value this build does not read, or no string, is held to the cap too.
            v.as_str()
                .and_then(|s| s.parse::<crate::config::PermissionPolicy>().ok())
                .is_none_or(|asked| policy_reach(asked) > policy_reach(cap))
        })
    };
    let to = serde_json::Value::String(cap.to_string());
    if over(params.get("policy")) {
        params["policy"] = to.clone();
    }
    if over(params.pointer("/_meta/acpmux/policy"))
        && let Some(meta) =
            params.pointer_mut("/_meta/acpmux").and_then(serde_json::Value::as_object_mut)
    {
        meta.insert("policy".into(), to);
    }
    params
}

/// Runs start/resume/stop. The hub grants nothing: check the stamped sender against
/// `meshRelay.controlFrom`, then act as `Origin::Peer` (`relay_connection_as`) with
/// `ConnAuth::MeshControl`, or `PeerToken` if `maxPolicy: approve-all`. None: unacked.
/// Not in `mesh.rs`: needs the hub.
pub trait ControlHook: Send + Sync {
    fn control<'a>(
        &'a self,
        hub: &'a Arc<Hub>,
        message: &'a InMessage,
    ) -> futures::future::BoxFuture<'a, Option<Ack>>;
}

/// Refuses every control message.
pub struct RefuseControl;

impl ControlHook for RefuseControl {
    fn control<'a>(
        &'a self,
        _hub: &'a Arc<Hub>,
        _message: &'a InMessage,
    ) -> futures::future::BoxFuture<'a, Option<Ack>> {
        Box::pin(async { Some(Ack::refused("this daemon runs no control messages")) })
    }
}

/// Owner-allowlisted controls via the peer path; handlers still check owners. The
/// `host join` person, reread per message (repairs need no restart); None: no `sameUser`.
pub type OwnUser = Arc<dyn Fn() -> Option<String> + Send + Sync>;

pub struct MeshControlHook {
    /// Owner grants; matched on hub stamps.
    pub allowed: Vec<MeshControlFrom>,
    own_user: OwnUser,
    ledger: ControlLedger,
    /// Replay needs a store; memory-only daemons fail closed.
    durable: bool,
    // Keep starts past their lease until done (not the 50 s ack); drop aborts them.
    tasks: StdMutex<tokio::task::JoinSet<()>>,
    slots: Arc<tokio::sync::Semaphore>,
}

impl MeshControlHook {
    pub fn new(allowed: Vec<MeshControlFrom>, path: Option<PathBuf>) -> Self {
        let durable = path.is_some();
        Self {
            allowed,
            own_user: Arc::new(|| None),
            ledger: ControlLedger::open(path),
            durable,
            tasks: StdMutex::new(Default::default()),
            slots: Arc::new(tokio::sync::Semaphore::new(RelayOptions::default().max_in_flight)),
        }
    }

    /// Where `sameUser` entries read this machine's own person.
    #[must_use]
    pub fn with_own_user(mut self, own_user: OwnUser) -> Self {
        self.own_user = own_user;
        self
    }
}

impl ControlHook for MeshControlHook {
    fn control<'a>(
        &'a self,
        hub: &'a Arc<Hub>,
        message: &'a InMessage,
    ) -> futures::future::BoxFuture<'a, Option<Ack>> {
        Box::pin(async move {
            // Authorize before the ledger, so revoking a grant beats cached results.
            let op = message.op.as_deref().unwrap_or_default();
            // Read the recorded person only when a `sameUser` entry could use it.
            let own_user = self
                .allowed
                .iter()
                .any(|entry| entry.same_user)
                .then(|| (self.own_user)())
                .flatten();
            if !self
                .allowed
                .iter()
                .any(|entry| entry.allows(&message.from, own_user.as_deref(), op))
            {
                return Some(Ack::refused("mesh.control_not_allowed"));
            }
            // Only a stamped person match gets the owner's profile.
            let same_person = own_user
                .as_deref()
                .filter(|user| !user.is_empty())
                .is_some_and(|user| message.from.user.as_deref() == Some(user))
                && self.allowed.iter().any(|entry| {
                    entry.same_user && entry.allows(&message.from, own_user.as_deref(), op)
                });
            // The widest policy the owner granted this sender for `op` here (`maxPolicy`).
            let cap = crate::mesh_relay_config::control_cap(
                &self.allowed,
                &message.from,
                own_user.as_deref(),
                op,
            )
            .unwrap_or_default();
            // Reads change nothing: no ledger, repeats rerun.
            if op == "read" {
                // Rename/retry/hold/tag need a lifecycle grant (`read::WRITE_METHODS`).
                let writes = ["start", "resume", "stop"].iter().any(|op| {
                    self.allowed
                        .iter()
                        .any(|entry| entry.allows(&message.from, own_user.as_deref(), op))
                });
                return Some(read::answer(hub, message, writes).await);
            }
            let sender = match message.from.daemon_id.as_deref().filter(|id| !id.is_empty()) {
                Some(daemon) => daemon.to_owned(),
                None => format!("user:{}", message.from.user.as_deref().unwrap_or_default()),
            };
            if !crate::mesh::is_message_id(&message.message_id) {
                return None;
            }
            if !self.durable {
                return Some(Ack::refused("mesh.control_not_durable"));
            }
            let permit = self.slots.clone().try_acquire_owned().ok();
            let claim = self.ledger.claim(&sender, message, permit.is_some());
            let receiver = match claim {
                Claim::Done(ack) => return Some(ack),
                Claim::Unknown => return None,
                Claim::Conflict => return Some(Ack::refused("mesh.control_id_conflict")),
                Claim::Waiting(receiver) => {
                    drop(permit);
                    receiver
                }
                Claim::New { key, receiver } => {
                    let (hub, message) = (hub.clone(), message.clone());
                    let execution = self.ledger.execution(key);
                    let mut tasks = self.tasks.lock_or_recover();
                    while tasks.try_join_next().is_some() {}
                    tasks.spawn(async move {
                        let _permit = permit;
                        let shutdown = hub.shutdown.notified();
                        tokio::pin!(shutdown);
                        shutdown.as_mut().enable();
                        if hub.is_stopping() {
                            return;
                        }
                        let outcome = tokio::select! {
                            ack = run_control(&hub, &message, cap, same_person) => ack,
                            () = &mut shutdown => None,
                        };
                        if let Some(ack) = outcome {
                            execution.finish(clip(ack));
                        }
                    });
                    receiver
                }
            };
            // Startups (90 s) outlive leases (60 s): no ack is pending; next lease replays.
            wait_control_result(receiver, Duration::from_secs(50)).await
        })
    }
}

async fn wait_control_result(
    mut receiver: watch::Receiver<Option<Ack>>,
    wait: Duration,
) -> Option<Ack> {
    tokio::time::timeout(wait, async move {
        loop {
            if let Some(ack) = receiver.borrow_and_update().clone() {
                return Some(ack);
            }
            if receiver.changed().await.is_err() {
                return None;
            }
        }
    })
    .await
    .ok()
    .flatten()
}

/// Keeps `_meta.acpmux.cmuxTools` (`hub/cmux_tools_answer.rs`) only if the hub stamped
/// a sending daemon.
fn without_unsent_answer(mut params: serde_json::Value, message: &InMessage) -> serde_json::Value {
    let from_daemon = message.from.daemon_id.as_deref().is_some_and(|id| !id.is_empty());
    if !from_daemon
        && let Some(meta) =
            params.pointer_mut("/_meta/acpmux").and_then(serde_json::Value::as_object_mut)
    {
        meta.remove(crate::hub::cmux_tools_answer::FIELD);
    }
    params
}

async fn run_control(
    hub: &Arc<Hub>,
    message: &InMessage,
    cap: crate::config::PermissionPolicy,
    same_person: bool,
) -> Option<Ack> {
    let Some(op) = message.op.as_deref() else {
        return Some(Ack::refused("control message has no operation"));
    };
    if message.body.len() > 64 * 1024 {
        return Some(Ack::refused("control body exceeds 64 KiB"));
    }
    let body: serde_json::Value = match serde_json::from_str(&message.body) {
        Ok(body) => body,
        Err(e) => return Some(Ack::refused(format!("invalid control body: {e}"))),
    };
    // v2 = pulled-manifest `move` (`hub/transfer_pull.rs`); others 1.
    let version = body.get("version").and_then(serde_json::Value::as_u64);
    let pulled_move = op == crate::mesh_relay_config::MOVE_OP
        && version == Some(crate::hub::transfer_pull::MANIFEST_PULL_WIRE_VERSION);
    if version != Some(1) && !pulled_move {
        return Some(Ack::refused(crate::hub::transfer_pull::OLD_VERSION_REFUSAL));
    }
    // Pull from the stamped daemon, not the body's (`hub/transfer_pull.rs`); only our person
    // with `move` gets here.
    if matches!(op, crate::mesh_relay_config::MOVE_OP | crate::mesh_relay_config::MOVE_FORGET_OP) {
        let source = message.from.daemon_id.as_deref().unwrap_or_default();
        let answered = if op == crate::mesh_relay_config::MOVE_OP {
            hub.transfer_pull_op(source, message.from.host.as_deref(), &body).await
        } else {
            hub.transfer_pull_forget(&body).await
        };
        return Some(match answered {
            Ok(result) => Ack::answered(&message.message_id, result.to_string()),
            Err(error) => Ack::refused(error.message),
        });
    }
    if op == crate::mesh_relay_config::MOVE_OUT_OP {
        let mut args = match crate::mesh_control::MoveOutParams::parse(body, "version") {
            Ok(args) => args,
            Err(why) => return Some(Ack::refused(why)),
        };
        // Only the hub's authenticated sender stamp identifies the requesting machine.
        if args.to.eq_ignore_ascii_case("local") {
            args.to = message.from.daemon_id.clone()?;
        }
        let result = crate::cli::run::session_move::move_out(hub, args).await;
        return Some(match result {
            Ok(result) => Ack::answered(&message.message_id, result.to_string()),
            Err(error) => Ack::refused(format!("{error:#}")),
        });
    }
    let mut params = match op {
        "start" => {
            let Some(params) = body.get("params").filter(|value| value.is_object()) else {
                return Some(Ack::refused("start control body has no params object"));
            };
            let params = params.clone();
            if params.get("host").is_some()
                || params.pointer("/_meta/acpmux/peer").is_some()
                || params.pointer("/_meta/acpmux/host").is_some()
            {
                return Some(Ack::refused("mesh control start cannot forward to another daemon"));
            }
            capped_start(without_unsent_answer(params, message), cap)
        }
        "resume" => serde_json::json!({}),
        // Reason, outcome, hub-stamped host (`close_why.rs`): recorded, never gating.
        "stop" => {
            let asked = body.get("params");
            let text = |key: &str| {
                asked
                    .and_then(|p| p.get(key))
                    .and_then(serde_json::Value::as_str)
                    .map(str::to_owned)
            };
            let from = message.from.host.as_deref().unwrap_or("an unnamed machine");
            let reason = match text("reason") {
                Some(reason) => format!("mesh stop from {from}: {reason}"),
                None => format!("mesh stop from {from}"),
            };
            let mut params = serde_json::json!({"reason": reason});
            if let Some(outcome) = text("outcome") {
                params["outcome"] = serde_json::Value::String(outcome);
            }
            params
        }
        _ => return Some(Ack::refused(format!("unsupported control operation {op:?}"))),
    };
    if matches!(op, "resume" | "stop") {
        // Exact local sessions only: no qualified target reaches the dispatcher.
        let target = crate::mesh::Target {
            session_id: message.to.session_id.clone(),
            name: message.to.name.clone(),
            ..Default::default()
        };
        let session = match hub.mesh_target(&target, None) {
            Ok(session) => session,
            Err(why) => return Some(Ack::refused(why)),
        };
        params["sessionId"] = serde_json::Value::String(session.id.clone());
    }
    super::lane_parent::mark_control_boundary(&mut params, same_person);
    let (tx, mut rx) = relay_connection_as(hub, control_auth(cap));
    let initialized = rpc_call(
        &tx,
        &mut rx,
        1,
        crate::rpc::method::INITIALIZE,
        serde_json::json!({
            "protocolVersion": 1,
            "clientCapabilities": {},
            "clientInfo": {"name": "acpmux-mesh-control", "version": crate::hub::VERSION},
            "_meta": crate::abi_hello::meta(),
        }),
    )
    .await;
    if let Err(error) = initialized {
        return error.ack();
    }
    let result = match op {
        "start" => rpc_call(&tx, &mut rx, 2, crate::rpc::method::SESSION_NEW, params).await,
        "stop" => rpc_call(&tx, &mut rx, 2, crate::rpc::method::SESSION_CLOSE, params).await,
        // Like CLI `session resume` (not ACP's reattach): release a held queue item.
        "resume" => {
            let info = match rpc_call(&tx, &mut rx, 2, crate::rpc::method::MUX_INFO, params.clone())
                .await
            {
                Ok(info) => info,
                Err(error) => return error.ack(),
            };
            let held = info["queue"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|entry| entry["held"] == true)
                .and_then(|entry| entry["promptId"].as_str())
                .map(str::to_owned);
            match held {
                Some(prompt_id) => {
                    // Keep the same server-derived provenance on the write after the read.
                    params["promptId"] = serde_json::json!(prompt_id);
                    params["op"] = serde_json::json!("resume");
                    rpc_call(&tx, &mut rx, 3, crate::rpc::method::MUX_QUEUE_EDIT, params).await
                }
                None => Ok(serde_json::json!({"resumed": false})),
            }
        }
        _ => return Some(Ack::refused("unsupported control operation")),
    };
    match result {
        Ok(result) => {
            let detail =
                result.get("sessionId").and_then(serde_json::Value::as_str).map(str::to_owned);
            Some(Ack::delivered(&message.message_id, detail))
        }
        Err(error) => error.ack(),
    }
}

enum ControlFailure {
    /// An RPC error proves that the target handler refused this operation.
    Refused(String),
    /// Lost reply: may have run; keep fence.
    Unknown,
}

impl ControlFailure {
    fn ack(self) -> Option<Ack> {
        match self {
            Self::Refused(reason) => Some(Ack::refused(reason)),
            Self::Unknown => None,
        }
    }
}

async fn rpc_call(
    tx: &mpsc::Sender<String>,
    rx: &mut mpsc::Receiver<String>,
    id: i64,
    method: &str,
    params: serde_json::Value,
) -> Result<serde_json::Value, ControlFailure> {
    tx.send(crate::rpc::Message::request(id, method, params).to_line())
        .await
        .map_err(|_| ControlFailure::Unknown)?;
    loop {
        let line = rx.recv().await.ok_or(ControlFailure::Unknown)?;
        let response = crate::rpc::Message::parse(&line).map_err(|_| ControlFailure::Unknown)?;
        if let crate::rpc::Message::Response { id: got, result, error } = response
            && got == serde_json::json!(id)
        {
            return match (result, error) {
                (Some(result), None) => Ok(result),
                (_, Some(error)) => Err(ControlFailure::Refused(refusal_detail(&error))),
                _ => Err(ControlFailure::Unknown),
            };
        }
    }
}

/// Ack detail of a refusal: message, code, `data.reason`. Reason splits same-text refusals
/// (`remote.mode_not_asking`/`remote.executable_refused`); the starter sees only the ack.
fn refusal_detail(error: &crate::rpc::RpcError) -> String {
    let reason =
        error.data.as_ref().and_then(|data| data.get("reason")).and_then(serde_json::Value::as_str);
    match reason {
        Some(reason) => format!("{} (code {}, reason {reason})", error.message, error.code),
        None => error.to_string(),
    }
}

/// The longest ack detail the hub takes, in characters.
const MAX_DETAIL_CHARS: usize = 1000;

fn clip(mut ack: Ack) -> Ack {
    if let Some(detail) = ack.detail.as_mut()
        && detail.chars().count() > MAX_DETAIL_CHARS
    {
        *detail = detail.chars().take(MAX_DETAIL_CHARS).collect();
    }
    ack
}

/// Sender label: `HOST/SESSION`, one line, within `fromAgent`'s length; never empty (another
/// machine's message is never the person's). Host: the book's entry for the hub-authenticated
/// `from.daemonId` ([`stamped_host`]), else the sender's own, else the daemon id. Session:
/// name, else id. The body is never read. Why: a stale hook's prompt hit a fleet unnamed
/// (2026-11-20); no one knew which machine to ask.
fn sender_name(message: &InMessage, book_host: Option<&str>) -> String {
    let clean = |s: &str| s.chars().filter(|c| !c.is_control()).collect::<String>();
    let field = |f: Option<&str>| clean(f.unwrap_or_default().trim());
    if let Some(address) =
        message.from.team_address.as_deref().map(str::trim).filter(|v| !v.is_empty())
    {
        let address = clean(address);
        let address = if address.starts_with('@') { address } else { format!("@{address}") };
        return address.chars().take(crate::hub::MAX_FROM_AGENT_CHARS).collect();
    }
    let host = match field(book_host) {
        host if host.is_empty() => field(message.from.host.as_deref()),
        host => host,
    };
    let name = match field(message.from.name.as_deref()) {
        name if name.is_empty() => field(message.from.session_id.as_deref()),
        name => name,
    };
    let daemon = field(message.from.daemon_id.as_deref());
    let named = match (host.is_empty(), name.is_empty()) {
        (false, false) => format!("{host}/{name}"),
        (true, false) if !daemon.is_empty() => format!("{name} on hub daemon {daemon}"),
        (true, false) => name,
        (false, true) => format!("a session on {host}"),
        (true, true) if !daemon.is_empty() => format!("a session on hub daemon {daemon}"),
        (true, true) => "a session on another machine".to_owned(),
    };
    named.chars().take(crate::hub::MAX_FROM_AGENT_CHARS).collect::<String>().trim().to_owned()
}

/// The machine the transport proves for a message no session sent (lane-gh broker's `acpmux
/// send`, an outside shell), as a relay record (`prompt_provenance::FROM_RELAY`) shown verified:
/// the book's host for the hub-stamped `from.daemonId`, else the hub's returned host. Session
/// from the sender's relay record only if it names the same machine. None with `fromSessionId`,
/// a team address, or no stamp ([`sender_name`]). Why: broker relays read "self-declared"
/// though the hub proved HOST.
fn hub_relay(message: &InMessage, book_host: Option<&str>) -> Option<RelaySender> {
    let from = &message.from;
    let present = |v: Option<&str>| v.map(str::trim).filter(|v| !v.is_empty()).is_some();
    if present(from.session_id.as_deref())
        || present(from.team_address.as_deref())
        || !present(from.daemon_id.as_deref())
    {
        return None;
    }
    let machine = book_host.or(from.host.as_deref()).map(str::trim).filter(|h| !h.is_empty())?;
    let carried = from.relay.as_ref().and_then(RelaySender::of);
    let (by, session) = match carried {
        Some(r) if r.machine == machine => (r.by, r.session),
        _ => (HUB_RELAY.to_owned(), None),
    };
    RelaySender::of(&json!({"by": by, "machine": machine, "session": session}))
}

/// [`hub_relay`] sender: `MACHINE/SESSION`, `PROGRAM on MACHINE`, or `MACHINE`.
fn relay_name(relay: &RelaySender) -> String {
    match &relay.session {
        None if relay.by != HUB_RELAY => {
            crate::prompt_provenance::relayed_label(&format!("{} on {}", relay.by, relay.machine))
        }
        _ => relay.name(),
    }
}

/// Relay named when the sender carried none.
const HUB_RELAY: &str = "mesh-hub";

/// The book's host for the hub-stamped `from.daemonId`: hub-proved, not sender-written.
fn stamped_host(hub: &Hub, message: &InMessage) -> Option<String> {
    let daemon = message.from.daemon_id.as_deref().map(str::trim).filter(|d| !d.is_empty())?;
    #[cfg(feature = "hub-carrier")]
    {
        hub.mesh_book_machine(daemon)
    }
    #[cfg(not(feature = "hub-carrier"))]
    {
        let _ = (hub, daemon);
        None
    }
}

/// Ack to send, or None to let the lease retry (target timeout, own link failed). A message
/// for another host or `own_daemon` is refused before anything acts, hooks included.
pub async fn deliver(
    hub: &Arc<Hub>,
    message: &InMessage,
    control: &dyn ControlHook,
    own_daemon: Option<&str>,
) -> Option<Ack> {
    // Sender display never changes delivery.
    let own_user = crate::cli::cloud_join::machine_user_id();
    let team = team_delivery(message, own_user.as_deref());
    if team
        && !hub.config.read().await.mesh_relay.as_ref().is_some_and(|relay| relay.team_messaging)
    {
        return Some(Ack::refused("team messaging is off on this daemon"));
    }
    if let Err(why) = hub.mesh_for_here(&message.to, own_daemon) {
        return Some(Ack::refused(why));
    }
    match message.kind {
        Kind::Prompt => {}
        Kind::Control => return control.control(hub, message).await,
        Kind::Unknown => return Some(Ack::refused("a message kind this daemon does not know")),
    }
    if message.body.trim().is_empty() {
        return Some(Ack::refused("the message is empty"));
    }
    let session = match hub.mesh_target(&message.to, own_daemon) {
        Ok(session) => session,
        Err(why) => return Some(Ack::refused(why)),
    };
    let prompt_id = message.message_id.as_str();
    let book_host = stamped_host(hub, message);
    // No session sent it: label it by the hub-proved machine, verified ([`hub_relay`]).
    let relay = hub_relay(message, book_host.as_deref());
    let from_name = match &relay {
        Some(relay) if !team => relay_name(relay),
        _ => sender_name(message, book_host.as_deref()),
    };
    // Team info by default: record, ack, no turn; a later inbox ack is the user action.
    if team && !start_work_allowed(message) {
        let stored = hub.receive_team_information(&session, prompt_id, &from_name, &message.body);
        if !stored {
            return None;
        }
        return Some(Ack::delivered(
            prompt_id,
            Some("information queued for the next turn boundary".into()),
        ));
    }
    if team && !hub.register_team_work(&session, prompt_id) {
        return None;
    }
    // Class from the first line (`mesh_send.rs` `carried`): else all files as fyi, no wake.
    let (class, text) =
        if team { (None, message.body.as_str()) } else { inline_class(&message.body) };
    // An agentless send (shell `acpmux send HOST/ID`, probe) asks as a question, as on a peer
    // link: an unclassed FYI won't wake an idle chat on first lease (#58035), so a moved
    // chat's owed turn never ran.
    let class = class.or_else(|| {
        (!team && names_no_sender(message)).then_some(crate::prompt_class::PromptClass::Question)
    });
    let body = if team {
        format!(
            "Team message from {}: {}\nThe team hub allows this message to start work; normal session permissions still apply.",
            from_name, message.body
        )
    } else {
        text.to_owned()
    };
    let mut request = json!({
        "sessionId": session.id,
        "prompt": [{"type": "text", "text": body}],
        "_meta": {"acpmux": {
            "steer": !team && message.mode == Mode::Now,
            "promptId": prompt_id,
            "resend": true,
            // Only a lease after the first waited (`prompt_provenance::resend_waited`).
            (crate::prompt_provenance::LEASE_ATTEMPT): message.attempt,
            "fromAgent": from_name,
            "teamMessage": team,
            "startWork": message.start_work,
        }},
    });
    if let Some(class) = class
        && let Some(mux) =
            request.pointer_mut("/_meta/acpmux").and_then(serde_json::Value::as_object_mut)
    {
        mux.insert("class".into(), class.as_str().into());
    }
    // Proved sender id (`mesh_send.rs`) for `prompt_provenance::FROM_SESSION_ID`; harness
    // claim separate.
    let sender = crate::prompt_provenance::BoundSender {
        session_id: message.from.session_id.clone(),
        harness: None,
        relay: relay.filter(|_| !team),
        display_name: None,
    };
    crate::hub::merge_mux_meta(&mut request, sender.mux_fields());
    // Harness claim for the chip, self-reported; daemon checks never cross the hub.
    if let Some(claim) = message.from.claim.as_ref().and_then(crate::sender_harness::sanitized)
        && let Some(mux) =
            request.pointer_mut("/_meta/acpmux").and_then(serde_json::Value::as_object_mut)
    {
        mux.insert(crate::sender_harness::META_KEY.into(), claim);
    }
    use super::outbox::Next;
    match super::outbox::attempt_once(hub, None, request, Origin::Peer).await {
        Ok(accepted) => Some(Ack::delivered(prompt_id, Some(acceptance(&accepted)))),
        // Paused pair: queued until resume.
        Err((why, Next::Held)) => Some(Ack::delivered(prompt_id, Some(format!("held: {why}")))),
        Err((why, Next::Fail)) => {
            Some(Ack { prompt_id: Some(prompt_id.to_owned()), ..Ack::refused(why) })
        }
        // Mid-move: lease retries; runs here if the move aborts.
        Err((why, Next::Moving)) => {
            tracing::info!(
                "mesh relay: {prompt_id} not delivered yet ({why}); its lease brings it back"
            );
            None
        }
        // Moved before running: forward via the hub ([`forward_moved`]). Refusing lost 191 of 576
        // super-highway ring sends (2026-11-28, 3 lanes, 40 moves).
        Err((why, Next::Moved(to))) if !team => {
            forward_moved(hub, &session, message, &to, &why).await
        }
        // Nothing here will run it (moved away, hub re-leases here; or session gone): refuse now with
        // where it went, not the hub's "leased 60 times" an hour on. Runs as `Origin::Peer`, not outbox.
        Err((why, next @ (Next::NoSession | Next::Moved(_) | Next::MovedToSocket { .. }))) => {
            Some(Ack {
                prompt_id: Some(prompt_id.to_owned()),
                ..Ack::refused(gone_reason(&why, &next))
            })
        }
        // Up to [`MAX_RETRY_LEASES`] leases, then refused with the last error.
        Err((why, Next::Retry | Next::Unsent | Next::Stale)) => {
            if message.attempt >= MAX_RETRY_LEASES {
                return Some(Ack {
                    prompt_id: Some(prompt_id.to_owned()),
                    ..Ack::refused(format!("not delivered after {} leases: {why}", message.attempt))
                });
            }
            tracing::info!(
                "mesh relay: {prompt_id} not delivered yet ({why}); its lease brings it back"
            );
            None
        }
    }
}

/// The ack detail for how the target took a relayed prompt, so `acpmux send --status` tells a
/// started, steered or queued turn from an inbox or hold keeping it without one.
pub(crate) fn acceptance(accepted: &serde_json::Value) -> String {
    let flag = |k: &str| accepted.get(k) == Some(&serde_json::Value::Bool(true));
    let state = accepted.get("state").and_then(serde_json::Value::as_str);
    let mut kind = if flag(crate::cli::output::HELD_IN_INBOX) {
        "inbox, held: the idle chat does not wake for it".to_owned()
    } else if flag("inbox") {
        "inbox".to_owned()
    } else if let Some(hold) = ["surgeHeld", "sessionHeld", "held"].into_iter().find(|k| flag(k)) {
        format!("held ({hold})")
    } else {
        match state {
            Some(state) => state.to_owned(),
            None if flag("queued") => "queued".to_owned(),
            None => "accepted".to_owned(),
        }
    };
    if let Some(turn) = accepted.get("turnId").and_then(serde_json::Value::as_str) {
        kind.push_str(&format!("; turnId {turn}"));
    }
    if let Some(thread) = accepted.get("threadId").and_then(serde_json::Value::as_str) {
        kind.push_str(&format!("; threadId {thread}"));
    }
    kind
}

/// Leases a prompt failing transiently (timeout, busy agent, recreated session) gets before
/// refusal with that reason; the hub's 60 one-minute leases (`Core.ts`) never said why.
pub const MAX_RETRY_LEASES: u32 = 10;

/// Refusal text: `why`, plus where a moved chat went.
fn gone_reason(why: &str, next: &super::outbox::Next) -> String {
    use super::outbox::Next;
    match next {
        Next::Moved(to) => format!("the chat moved to {to}: {why}"),
        Next::MovedToSocket { socket, session } => {
            format!("the chat moved to daemon {socket} as {session}: {why}")
        }
        _ => why.to_owned(),
    }
}

/// Hub wait for a moved chat's forward; then the lease retries under the same key.
const FORWARD_WAIT: Duration = Duration::from_secs(30);

/// Forwards `message`, whose chat moved to `to` (`HOST/SESSION`), through the hub under
/// [`forward_key`], same text, mode, sender. Acked once the hub takes it; unacked if it doesn't
/// answer (lease, same key); refused naming `to` if the hub refuses, `to` has no host, or no hub.
///
/// Exactly once: taken before the move (logged id): acked, not reposted; one hub message per
/// (message, destination), deduped there by prompt id (`resend`, `hub/prompt_ledger.rs`).
/// Tombstones chain one hop per daemon to the live copy.
async fn forward_moved(
    hub: &Arc<Hub>,
    session: &Arc<crate::hub::Session>,
    message: &InMessage,
    to: &str,
    why: &str,
) -> Option<Ack> {
    let prompt_id = message.message_id.as_str();
    // Taken here before the move (lost ack, restart): moved with the chat, so ack only.
    let (ledger_hub, ledger_session, id) = (hub.clone(), session.clone(), prompt_id.to_owned());
    let known =
        tokio::task::spawn_blocking(move || ledger_hub.knows_prompt(&ledger_session, &id, true));
    if known.await.unwrap_or(false) {
        return Some(Ack::delivered(
            prompt_id,
            Some(format!("taken here before the chat moved to {to}")),
        ));
    }
    let refuse = |detail: String| {
        Some(Ack { prompt_id: Some(prompt_id.to_owned()), ..Ack::refused(detail) })
    };
    let moved = || gone_reason(why, &super::outbox::Next::Moved(to.to_owned()));
    let (Some((host, session)), Some(mesh)) = (to.split_once('/'), hub.mesh.get()) else {
        return refuse(moved());
    };
    let post = crate::mesh::OutMessage {
        to: crate::mesh::Target {
            session_id: Some(session.to_owned()),
            host: Some(host.to_owned()),
            ..Default::default()
        },
        from: message.from.clone(),
        kind: Kind::Prompt,
        op: None,
        body: message.body.clone(),
        mode: message.mode,
        idempotency_key: forward_key(prompt_id, to),
    };
    let posted = tokio::time::timeout(FORWARD_WAIT, mesh.send(&post)).await.unwrap_or_else(|_| {
        Err(HubError::unavailable(format!("no answer within {}s", FORWARD_WAIT.as_secs())))
    });
    match posted {
        Ok(receipt) => {
            tracing::info!(
                "mesh relay: {prompt_id} for a chat that moved, forwarded to {to} as {}",
                receipt.message_id
            );
            Some(Ack::delivered(
                prompt_id,
                Some(format!(
                    "forwarded: the chat moved to {to}; hub message {}",
                    receipt.message_id
                )),
            ))
        }
        Err(e) if crate::mesh_retry::transient(&e, true) => {
            tracing::info!(
                "mesh relay: {prompt_id} not forwarded to {to} yet ({e}); its lease brings it back"
            );
            None
        }
        Err(e) => refuse(format!("{}; the forward was refused: {e}", moved())),
    }
}

/// Sender-less: no session, name, relay or team address (cf. `peer_forward::name_sender`).
fn names_no_sender(message: &InMessage) -> bool {
    let blank = |v: Option<&str>| v.is_none_or(|v| v.trim().is_empty());
    let from = &message.from;
    blank(from.session_id.as_deref())
        && blank(from.name.as_deref())
        && blank(from.team_address.as_deref())
        && from.relay.is_none()
}

/// Team rules (info unless the hub allows work): every team address; a session prompt marked
/// `startWork`, unless the same person sent it (their prompt is a turn, e2e 2026-11-05).
fn team_delivery(message: &InMessage, own_user: Option<&str>) -> bool {
    if message.to.team_address.is_some() {
        return true;
    }
    if message.start_work.is_none() {
        return false;
    }
    let own = own_user.filter(|own| !own.is_empty());
    let same_person = message.from.team_address.is_none()
        && own.is_some_and(|own| message.from.user.as_deref() == Some(own));
    !same_person
}

fn start_work_allowed(message: &InMessage) -> bool {
    matches!(message.start_work, Some(StartWork::Allowed))
}

/// First-line class (`[block]` etc., `mesh_send.rs` `class_line`) and the rest; else none
/// and the whole text.
fn inline_class(body: &str) -> (Option<crate::prompt_class::PromptClass>, &str) {
    let (first, rest) = body.split_once('\n').unwrap_or((body, ""));
    let class = first
        .trim()
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .and_then(crate::prompt_class::PromptClass::parse);
    match class {
        Some(class) if !rest.trim().is_empty() => (Some(class), rest.trim_start_matches('\n')),
        _ => (None, body),
    }
}

#[cfg(test)]
#[path = "mesh_relay_tests.rs"]
mod tests;

#[cfg(test)]
mod slot_tests;

mod delivery;

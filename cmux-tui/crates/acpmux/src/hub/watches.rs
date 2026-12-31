//! Durable wake subscriptions. Watch checkpoints and owed messages commit together;
//! outbox retries use the same prompt id, including across daemon restart.
use super::watch_events;
pub(crate) use super::watch_events::seed;
use super::{Hub, HubEvent};
use crate::hub::outbox::{Delivery, State};
use crate::rpc::RpcError;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
#[cfg(test)]
use std::{future::Future, pin::Pin, sync::OnceLock};
use tokio::sync::{Notify, broadcast};
#[path = "watch_timers.rs"]
pub(crate) mod timers;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Watch {
    pub id: String,
    pub to: String,
    pub sessions: Vec<String>,
    pub until: Vec<String>,
    pub match_text: Option<String>,
    /// Which text of a turn `match_text` is looked for in (`watch_events::MatchIn`). Older
    /// files have none: the whole turn, as before.
    #[serde(default, skip_serializing_if = "watch_events::MatchIn::is_turn")]
    pub match_in: watch_events::MatchIn,
    pub once: bool,
    pub caller: Option<String>,
    pub active: bool,
    pub cursors: BTreeMap<String, watch_events::Cursor>,
    pub offline: BTreeSet<String>,
    /// A time watch (`watch_timers.rs`): when it next falls due, in ms since the epoch. A state
    /// watch has none. Every time field is optional so files of older daemons still open.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub due_ms: Option<u64>,
    /// `--every`: the period of a recurring time watch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub every_ms: Option<u64>,
    /// `--until` of an `--every` watch: no fire is due after this.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_ms: Option<u64>,
    /// The message a time watch sends when it falls due.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
}

impl Watch {
    fn status(&self) -> Value {
        let mut v = json!({"id": self.id, "to": self.to, "sessions": self.sessions, "until": self.until,
            "match": self.match_text, "matchIn": self.match_in, "once": self.once, "active": self.active, "offline": self.offline});
        if self.prompt.is_some() {
            v["nextDueMs"] = json!(self.due_ms);
            v["everyMs"] = json!(self.every_ms);
            v["endMs"] = json!(self.end_ms);
            v["prompt"] = json!(self.prompt);
        }
        v
    }
}
#[derive(Clone, Default, Serialize, Deserialize)]
struct Saved {
    watches: BTreeMap<String, Watch>,
    pending: BTreeMap<String, Delivery>,
    /// Peers a watcher session has been told are offline: watcher session -> peer -> when the
    /// peer was first seen online again (None while it is offline or flapping). One notice per
    /// watcher per peer per offline episode, not one per watch per flap.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    peer_notes: BTreeMap<String, BTreeMap<String, Option<u64>>>,
    /// How many offline readings of each peer were committed since the daemon started. A page
    /// reads it before it asks the peer; its online stamp lands only if no drop came in between
    /// (`note_online`). Not saved: a restart has no page in flight.
    #[serde(skip)]
    drops: BTreeMap<String, u64>,
}
/// A peer must stay online this long before an offline notice counts as over: a flap shorter
/// than this is the same episode, so it makes no second notice.
const PEER_STABLE_MS: u64 = 60_000;
impl Saved {
    /// A watcher with no active watch left on a peer owes no episode state for that peer: a
    /// later watch on it starts a fresh episode and is told. Kept per watcher and peer: a live
    /// watch of the same watcher on another peer (or a time watch) does not keep this peer's note.
    fn prune_peer_notes(&mut self) {
        let live: BTreeSet<(&str, &str)> = self
            .watches
            .values()
            .filter(|w| w.active)
            .flat_map(|w| {
                w.sessions
                    .iter()
                    .filter_map(|k| k.split_once('/'))
                    .map(|(peer, _)| (w.to.as_str(), peer))
            })
            .collect();
        self.peer_notes.retain(|to, notes| {
            notes.retain(|peer, _| live.contains(&(to.as_str(), peer.as_str())));
            !notes.is_empty()
        });
    }
}
#[derive(Default)]
struct Inner {
    saved: Saved,
    path: Option<PathBuf>,
}
const REMOTE_WORKERS: usize = 8;

#[cfg(test)]
type ReadHook = Arc<
    dyn Fn(String) -> Pin<Box<dyn Future<Output = Result<bool, RpcError>> + Send>> + Send + Sync,
>;
// test-hook-allow: serialized by HOOK_TEST, which both tests that set it hold until they clear it
#[cfg(test)]
static READ_HOOK: OnceLock<Mutex<Option<ReadHook>>> = OnceLock::new();
/// `READ_HOOK` is one per process: the tests that set it run one at a time. It lives beside the hook
/// (the test-hook check reads one file), not in watches_tests.rs.
#[cfg(test)]
static HOOK_TEST: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
#[derive(Default)]
struct Jobs {
    ready: VecDeque<String>,
    // Dirty while running, plus consecutive failures; one entry per peer/session.
    pending: BTreeMap<String, (bool, u8)>,
    // A source that failed waits here until its deadline, not in a worker: a worker that slept
    // out a failing source's backoff left healthy sources (other peers too) unread for as long.
    retry: BTreeMap<String, tokio::time::Instant>,
}
impl Jobs {
    fn enqueue(&mut self, key: String) {
        if let Some((dirty, _)) = self.pending.get_mut(&key) {
            *dirty = true;
        } else {
            self.pending.insert(key.clone(), (false, 0));
            self.ready.push_back(key);
        }
    }
    /// The next source to read, or when the soonest waiting retry is due (None: none waits).
    fn take(&mut self, now: tokio::time::Instant) -> Result<String, Option<tokio::time::Instant>> {
        let due: Vec<String> =
            self.retry.iter().filter(|(_, at)| **at <= now).map(|(k, _)| k.clone()).collect();
        for key in due {
            self.retry.remove(&key);
            self.ready.push_back(key);
        }
        let Some(key) = self.ready.pop_front() else {
            return Err(self.retry.values().min().copied());
        };
        if let Some(pending) = self.pending.get_mut(&key) {
            pending.0 = false;
        }
        Ok(key)
    }
}
#[derive(Default)]
pub struct Watches {
    inner: Mutex<Inner>,
    /// Held by a change through its save (`change`), never by a reader.
    saving: Mutex<()>,
    wake: Notify,
    /// Wakes the timer task to re-arm after an add or remove (`watch_timers.rs`).
    timers: Notify,
    jobs: Mutex<Jobs>,
    available: Notify,
    /// Tests: how often the loop of `start` came around, and a panic asked of its next pass.
    #[cfg(test)]
    passes: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    panic_next: std::sync::atomic::AtomicBool,
}
impl Watches {
    #[cfg(test)]
    fn test_pass(&self) {
        use std::sync::atomic::Ordering;
        self.passes.fetch_add(1, Ordering::SeqCst);
        assert!(!self.panic_next.swap(false, Ordering::SeqCst), "watch loop test panic");
    }
    pub(super) fn peer_settled(&self) {
        self.wake.notify_one();
    }
    pub fn open(&self, path: &Path) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.saved = match std::fs::read(path)
            .and_then(|b| serde_json::from_slice::<Saved>(&b).map_err(std::io::Error::other))
        {
            Ok(mut saved) => {
                // A watch saved before `match` was capped keeps its wake, with the match cut.
                for w in saved.watches.values_mut() {
                    if crate::hub::cap_match(&mut w.match_text) {
                        tracing::warn!(
                            "watch {}: saved match past {} bytes, cut to that; its cursors start the turn's match over",
                            w.id,
                            crate::hub::MAX_MATCH_BYTES
                        );
                        // The tail and `matched` were kept for the old pattern: the cut one
                        // searched across the old tail would wake on text already passed.
                        for c in w.cursors.values_mut() {
                            c.tail = String::new();
                            c.matched = false;
                        }
                    }
                }
                // A file of an older daemon kept a note while the watcher had a watch on any
                // peer: drop the notes no active watch on that peer keeps, before a new watch.
                saved.prune_peer_notes();
                saved
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Saved::default(),
            Err(e) => {
                let bad = path.with_extension(format!("json.bad-{}", crate::store::now_ms()));
                tracing::warn!(
                    "watch state {} unavailable: {e}; preserving at {}",
                    path.display(),
                    bad.display()
                );
                if let Err(e) = crate::home_fs::rename(path, bad) {
                    tracing::warn!("cannot preserve watch state: {e}");
                }
                Saved::default()
            }
        };
        inner.path = Some(path.into());
    }
    // Do not acknowledge a mutation that could not be saved; keep the previous
    // checkpoint so a later event/restart can retry without losing the wake.
    fn change<T>(&self, f: impl FnOnce(&mut Saved) -> T) -> Result<T, RpcError> {
        // The copy, its bytes and the synced write (two fsyncs) wait outside `inner`, which
        // `list`, `snapshot` and `drain` read under: holding it through the disk stalled every
        // worker that read the watches behind each save, and under the duress bench's bigchat
        // leg a watch_add spent 570 ms there ("whatever we need to cut, we cut"). `saving`
        // keeps the changes in order: every one of them goes through here, so none lands
        // between the copy and its install.
        let _saving = self.saving.lock().unwrap_or_else(|e| e.into_inner());
        let (mut next, path) = {
            let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            (inner.saved.clone(), inner.path.clone())
        };
        let result = f(&mut next);
        if let Some(path) = path {
            // Off this worker (`qos::off_worker`): an accept or a hello queued behind a save
            // does not wait out its fsyncs.
            crate::qos::off_worker(|| {
                let bytes =
                    serde_json::to_vec(&next).map_err(|e| RpcError::internal(e.to_string()))?;
                crate::config::write_atomic(&path, &bytes)
                    .map_err(|e| RpcError::internal(format!("cannot save watches: {e}")))
            })?;
        }
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).saved = next;
        Ok(result)
    }
    pub fn add(&self, watch: Watch) -> Result<Value, RpcError> {
        let result = watch.status();
        self.change(|s| s.watches.insert(watch.id.clone(), watch))?;
        self.wake.notify_one();
        self.timers.notify_one();
        Ok(result)
    }
    pub fn list(&self, hub: &Hub) -> Value {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        json!({"watches": inner.saved.watches.values().map(Watch::status).collect::<Vec<_>>(),
            "deliveries": inner.saved.pending.values().map(|d| hub.outbox.get(&d.id).unwrap_or_else(|| d.clone()).status()).collect::<Vec<_>>()})
    }
    /// No watch and no message one owes (`Hub::in_use`).
    pub(crate) fn is_empty(&self) -> bool {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.saved.watches.is_empty() && inner.saved.pending.is_empty()
    }
    /// Remove a watch: it makes no new wake. Wakes it already owes stay pending and are still
    /// delivered (`drain`), since their events happened before the removal; returns how many.
    pub fn remove(&self, id: &str) -> Result<Option<usize>, RpcError> {
        let removed = self.change(|s| {
            s.watches.remove(id)?;
            s.prune_peer_notes();
            Some(s.pending.values().filter(|d| watch_of(d) == Some(id)).count())
        })?;
        self.timers.notify_one();
        Ok(removed)
    }
    pub fn start(hub: &Arc<Hub>) {
        for _ in 0..REMOTE_WORKERS {
            tokio::spawn(remote_worker(Arc::clone(hub)));
        }
        let weak = Arc::downgrade(hub);
        let timer_weak = weak.clone();
        // One task sleeps until the earliest time watch is due; an add or remove re-arms it.
        crate::supervise::restarting("watch-timer", &hub.fatal, move || {
            let weak = timer_weak.clone();
            async move {
                let Some(hub) = weak.upgrade() else { return };
                hub.wait_logs().await;
                hub.wait_startup().await;
                loop {
                    let rearm = hub.watches.timers.notified();
                    let now = crate::store::now_ms();
                    let earliest = match hub.watches.fire_timers(now) {
                        Ok((fired, earliest)) => {
                            if !fired.is_empty() {
                                tracing::info!(
                                    "watch timer fired {}: {}",
                                    fired.len(),
                                    fired.join(" ")
                                );
                                drain(&hub, false);
                            }
                            earliest
                        }
                        Err(e) => {
                            // Not saved: nothing fired. Try again soon rather than never.
                            tracing::error!("watch timer: {e}");
                            Some(now + timers::SLACK_MS)
                        }
                    };
                    let sleep = async {
                        match earliest {
                            Some(due) => {
                                let ms = due
                                    .saturating_sub(crate::store::now_ms())
                                    .min(timers::MAX_SLEEP_MS);
                                tokio::time::sleep(std::time::Duration::from_millis(ms)).await
                            }
                            None => std::future::pending().await,
                        }
                    };
                    tokio::select! {
                        () = hub.shutdown.notified() => break,
                        () = rearm => {}
                        () = sleep => {}
                    }
                }
            }
        });
        // After a panic the loop starts over: subscribed again, then a full reconcile.
        crate::supervise::restarting("watch", &hub.fatal, move || {
            let weak = weak.clone();
            async move {
                let Some(hub) = weak.upgrade() else { return };
                let mut events = hub.subscribe_control(); // Subscribe before startup/reconciliation.
                hub.wait_logs().await;
                hub.wait_startup().await;
                let mut refresh = true;
                loop {
                    #[cfg(test)]
                    hub.watches.test_pass();
                    if refresh && let Err(e) = reconcile(&hub).await {
                        tracing::error!("watch: {e}");
                    }
                    refresh = tokio::select! {
                        () = hub.shutdown.notified() => break,
                        () = hub.watches.wake.notified() => true,
                        () = hub.outbox.changed.notified() => { drain(&hub, false); false },
                        e = events.recv() => match e {
                            Ok(e) => concerns(&hub, &e),
                            Err(broadcast::error::RecvError::Lagged(_)) => true,
                            Err(broadcast::error::RecvError::Closed) => break,
                        }
                    };
                    // Coalesce already queued changes; no timer and no periodic reads.
                    loop {
                        match events.try_recv() {
                            Ok(e) => refresh |= concerns(&hub, &e),
                            Err(broadcast::error::TryRecvError::Lagged(_)) => refresh = true,
                            Err(_) => break,
                        }
                    }
                }
            }
        });
    }
}
fn concerns(hub: &Hub, e: &HubEvent) -> bool {
    // Stream chunks do not resolve watches. Read their journal only on a state change.
    if !matches!(e.record.dir.as_str(), "mux" | "peer") {
        return false;
    }
    let key = match &e.remote {
        Some(r) => format!("{}/{}", r.peer, e.session_id),
        None => e.session_id.as_str().to_owned(),
    };
    let inner = hub.watches.inner.lock().unwrap_or_else(|e| e.into_inner());
    inner.saved.watches.values().any(|w| w.active && w.sessions.contains(&key))
        || inner.saved.pending.values().any(|d| d.target == key)
}
/// Bind a name once. A rename or a new session reusing it cannot retarget a watch.
pub fn resolve(hub: &Hub, key: &str) -> Result<String, RpcError> {
    if let Ok(s) = hub.resolve(key) {
        return Ok(s.id.clone());
    }
    hub.resolve_remote(key)
        .map(|(p, id, _)| format!("{}/{id}", p.name))
        .or_else(|| {
            let id = hub.mesh_book_resolve(key)?;
            let host = key
                .split_once('/')
                .map(|(host, _)| host.to_owned())
                .or_else(|| hub.mesh_book_host(&id))?;
            Some(format!("{host}/{id}"))
        })
        .ok_or_else(|| RpcError::not_found(format!("no session matches {key:?}; run acpmux ls")))
}
pub(super) fn summary(hub: &Hub, key: &str) -> Value {
    if let Ok(s) = hub.resolve(key) {
        return hub.session_summary(&s);
    }
    if let Some((_, _, s)) = hub.resolve_remote(key) {
        return s;
    }
    if let Some(row) = hub.mesh_book_row(key) {
        return row.summary.value();
    }
    if let Some((peer, _)) = key.split_once('/') {
        if hub.peer(peer).is_some_and(|p| {
            p.connected.load(std::sync::atomic::Ordering::SeqCst) && *p.settled().borrow() > 0
        }) || hub.mesh_book_has_host(peer)
        {
            return json!({"status": "closed", "missing": true});
        }
        json!({"status": "unreachable", "stale": true})
    } else {
        json!({"status": "closed", "missing": true})
    }
}
// Checkpoint each successful page together with its wakes. Concurrent sources merge
// only their own cursor; a stale reader cannot resurrect a removed/resolved watch.
fn commit(
    hub: &Hub,
    old: &Watch,
    next: &Watch,
    key: &str,
    lines: Vec<String>,
    offline_notice: Option<String>,
    resolved: bool,
) -> Result<(), RpcError> {
    if old.cursors == next.cursors
        && old.offline == next.offline
        && lines.is_empty()
        && offline_notice.is_none()
    {
        return Ok(());
    }
    hub.watches.change(|saved| {
        let Some(w) = saved.watches.get_mut(&old.id) else { return };
        if !w.active || w.cursors.get(key) != old.cursors.get(key) {
            return;
        }
        if !resolved
            && key
                .split_once('/')
                .is_some_and(|(p, _)| next.offline.contains(p) && w.offline.contains(p))
        {
            return;
        }
        if let Some(cursor) = next.cursors.get(key) {
            w.cursors.insert(key.into(), cursor.clone());
        }
        if let Some((peer, _)) = key.split_once('/') {
            if next.offline.contains(peer) {
                w.offline.insert(peer.into());
            } else {
                w.offline.remove(peer);
            }
        }
        if resolved {
            w.active = false;
        }
        let mut lines = lines;
        if let (Some(notice), Some((peer, _))) = (&offline_notice, key.split_once('/')) {
            let now = crate::store::now_ms();
            *saved.drops.entry(peer.into()).or_default() += 1;
            let notes = saved.peer_notes.entry(w.to.clone()).or_default();
            let new_episode = match notes.get(peer) {
                None => true,
                Some(None) => false,
                Some(Some(back)) => now.saturating_sub(*back) >= PEER_STABLE_MS,
            };
            notes.insert(peer.into(), None);
            if new_episode {
                lines.push(notice.clone());
            }
        }
        if !lines.is_empty() {
            let id = uuid::Uuid::now_v7().to_string();
            let text = format!("acpmux watch {}:\n{}", w.id, lines.join("\n\n"));
            saved.pending.insert(id.clone(), timers::delivery(w, id, text, resolved));
        }
        saved.prune_peer_notes();
    })
}
/// The peer answered for one of watch `id`'s sources: stamp when it was first seen back, so the
/// next drop at least `PEER_STABLE_MS` later is a new episode (`commit`) and a flap inside the
/// window is the same one. No message, by design: a quiet peer never pages again, so any "back
/// online" line would depend on a read that may not come.
///
/// `seen` is `drops_of(peer)` read before the peer was asked. The answer was read outside the
/// save, so another watch's page may have committed a drop since; then this answer is older than
/// that drop and stamps nothing (it would mark an offline episode as back).
fn note_online(hub: &Hub, id: &str, peer: &str, seen: u64) -> Result<(), RpcError> {
    let now = crate::store::now_ms();
    hub.watches.change(|saved| {
        if saved.drops.get(peer).copied().unwrap_or(0) != seen {
            return;
        }
        let Some(w) = saved.watches.get(id).filter(|w| w.active) else { return };
        if let Some(back) = saved.peer_notes.get_mut(&w.to).and_then(|n| n.get_mut(peer)) {
            back.get_or_insert(now);
        }
    })
}
/// Offline readings of `peer` committed so far (`Saved::drops`).
fn drops_of(hub: &Hub, peer: &str) -> u64 {
    let inner = hub.watches.inner.lock().unwrap_or_else(|e| e.into_inner());
    inner.saved.drops.get(peer).copied().unwrap_or(0)
}
fn snapshot(hub: &Hub) -> Vec<Watch> {
    let inner = hub.watches.inner.lock().unwrap_or_else(|e| e.into_inner());
    inner.saved.watches.values().filter(|w| w.active).cloned().collect()
}
async fn page(hub: &Hub, id: &str, key: &str) -> Result<bool, RpcError> {
    #[cfg(test)]
    let read_hook =
        READ_HOOK.get_or_init(Mutex::default).lock().unwrap_or_else(|e| e.into_inner()).clone();
    #[cfg(test)]
    if let Some(read) = read_hook {
        return read(key.to_owned()).await;
    }
    let Some(old) = snapshot(hub).into_iter().find(|w| w.id == id) else { return Ok(false) };
    let mut next = old.clone();
    let seen = key.split_once('/').map_or(0, |(peer, _)| drops_of(hub, peer));
    let s = summary(hub, key);
    if s["stale"] == true || s["status"] == "unreachable" {
        let peer = key.split('/').next().unwrap_or(key);
        let beat = hub.mesh_book_beat(peer);
        if hub.peer(peer).is_some_and(|p| {
            crate::peer_link::offline_verdict(&p.link(), beat, crate::store::now_ms())
        }) && next.offline.insert(peer.into())
        {
            commit(
                hub,
                &old,
                &next,
                key,
                Vec::new(),
                Some(format!(
                    "Peer {peer} is offline; this does not resolve the watch. Run acpmux machine doctor {peer} --json."
                )),
                false,
            )?;
        }
        return Ok(false);
    }
    if let Some((peer, _)) = key.split_once('/') {
        next.offline.remove(peer);
        note_online(hub, id, peer, seen)?;
    }
    let (rows, more) = watch_events::collect(hub, &mut next, key).await?;
    let resolved = !rows.is_empty();
    commit(hub, &old, &next, key, rows, None, resolved)?;
    Ok(more && !resolved)
}
// Called before local deletion too: no peer I/O can delay saving an owed wake.
pub(super) async fn before_purge(hub: &Hub, key: &str) -> Result<(), RpcError> {
    for w in snapshot(hub).into_iter().filter(|w| w.sessions.iter().any(|s| s == key)) {
        while page(hub, &w.id, key).await? {}
    }
    hub.watches.wake.notify_one();
    Ok(())
}
async fn reconcile(hub: &Arc<Hub>) -> Result<(), RpcError> {
    let watches = snapshot(hub);
    for w in &watches {
        for key in w.sessions.iter().filter(|k| !k.contains('/')) {
            while page(hub, &w.id, key).await? {}
        }
    }
    drain(hub, true); // Dispatch local wakes before starting any remote read.
    let mut jobs = hub.watches.jobs.lock().unwrap_or_else(|e| e.into_inner());
    for key in watches.into_iter().flat_map(|w| w.sessions).filter(|k| k.contains('/')) {
        jobs.enqueue(key);
    }
    hub.watches.available.notify_one();
    Ok(())
}
/// The hub's answer to a Cloud machine that reads a chat on another machine (cmux-platform
/// MeshCore): it is not allowed, now or later.
const CLOUD_MACHINE_SCOPE: &str = "mesh.cloud_machine_scope";

/// Whether a source's failed read is refused for good. Any other failure is tried again.
fn refused_for_good(e: &RpcError) -> bool {
    e.data.as_ref().and_then(|d| d["reason"].as_str()) == Some(CLOUD_MACHINE_SCOPE)
}

/// Takes the source `key`, which this machine may never read, out of watch `id` and tells the
/// watch's owner once, in the same save. A watch with no source left ends.
fn end_source(hub: &Hub, id: &str, key: &str) -> Result<(), RpcError> {
    hub.watches.change(|saved| {
        let Some(w) = saved.watches.get_mut(id).filter(|w| w.active) else { return };
        if !w.sessions.iter().any(|s| s == key) {
            return;
        }
        w.sessions.retain(|s| s != key);
        w.cursors.remove(key);
        let done = w.sessions.is_empty();
        w.active = !done;
        let end = if done { "The watch has ended." } else { "The watch goes on for its other chats." };
        let text = format!(
            "acpmux watch {id}:\n{key} can't be watched from here: a Cloud machine is not allowed to \
             read a chat on another machine. {end}"
        );
        let prompt = uuid::Uuid::now_v7().to_string();
        saved.pending.insert(prompt.clone(), timers::delivery(w, prompt, text, done));
        saved.prune_peer_notes();
    })
}

/// How many times a failing watch source's retry wait doubles from 250 ms.
pub const WATCH_RETRY_STEPS: u8 = 10;

async fn remote_worker(hub: Arc<Hub>) {
    loop {
        let available = hub.watches.available.notified();
        let next = hub
            .watches
            .jobs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take(tokio::time::Instant::now());
        let key = match next {
            Ok(key) => key,
            Err(due) => {
                let retry = async {
                    match due {
                        Some(at) => tokio::time::sleep_until(at).await,
                        None => std::future::pending().await,
                    }
                };
                tokio::select! {
                    () = hub.shutdown.notified() => return,
                    () = available => {}
                    () = retry => {}
                }
                continue;
            }
        };
        hub.watches.available.notify_one(); // Let another worker take the next source.
        let (mut more, mut failed) = (false, false);
        for w in snapshot(&hub).into_iter().filter(|w| w.sessions.contains(&key)) {
            let result = tokio::select! {
                () = hub.shutdown.notified() => return,
                result = page(&hub, &w.id, &key) => result,
            };
            match result {
                Ok(next) => more |= next,
                Err(e) if refused_for_good(&e) => {
                    tracing::warn!("watch {} source {key} ends: {e}", w.id);
                    if let Err(e) = end_source(&hub, &w.id, &key) {
                        // Not saved: the source is read again later, and refused again.
                        failed = true;
                        tracing::error!("watch {} source {key}: {e}", w.id);
                    }
                }
                Err(e) => {
                    failed = true;
                    tracing::warn!("watch {} source {key}: {e}", w.id);
                }
            }
        }
        drain(&hub, false);
        let mut jobs = hub.watches.jobs.lock().unwrap_or_else(|e| e.into_inner());
        let state = jobs.pending.entry(key.clone()).or_default();
        // A source that keeps failing is asked again at most every ~2 min (250 ms << 9), not
        // every 8 s: each failed read is a whole page the peer still sent. It waits in the
        // queue; this worker goes on to the next source at once.
        state.1 = if failed { (state.1 + 1).min(WATCH_RETRY_STEPS) } else { 0 };
        if failed {
            let wait = std::time::Duration::from_millis(250 << (state.1 - 1));
            jobs.retry.insert(key, tokio::time::Instant::now() + wait);
            hub.watches.available.notify_one(); // An idle worker learns the new deadline.
        } else if more || jobs.pending.get(&key).is_some_and(|pending| pending.0) {
            jobs.ready.push_back(key);
            hub.watches.available.notify_one();
        } else {
            jobs.pending.remove(&key);
        }
    }
}
fn watch_of(d: &Delivery) -> Option<&str> {
    d.request.pointer("/_meta/acpmux/watchId").and_then(Value::as_str)
}
// Delivered is the recipient's acceptance (queued or steered into its turn), not that its agent
// read the wake; Held hands the wake to the outbox, which runs it when the person resumes the
// pair. Either way the outbox owns it from here, so the watch stops owing it.
//
// A wake that failed past its day (`Delivery::past_retry_window`) is settled too: the outbox
// bounced it once, and sent again it fails at once. Queued again on every reconcile, four watch
// wakes on huge-blue failed and bounced 6,333 times over 16 days (3,146 of the 3,703 failures
// `acpmux ls` counted in 36 h), each "oldest waiting 1383760 s".
fn drain(hub: &Arc<Hub>, retry: bool) {
    let pending = hub.watches.inner.lock().unwrap_or_else(|e| e.into_inner()).saved.pending.clone();
    let now = crate::store::now_ms();
    for d in pending.into_values() {
        match hub.outbox.get(&d.id) {
            Some(sent)
                if matches!(sent.state, State::Delivered | State::Held)
                    || (sent.state == State::Failed && sent.past_retry_window(now)) =>
            {
                if let Err(e) = hub.watches.change(|s| {
                    s.pending.remove(&d.id);
                    if d.request.pointer("/_meta/acpmux/watchDone") == Some(&json!(true))
                        && let Some(id) = watch_of(&d)
                    {
                        s.watches.remove(id);
                        s.prune_peer_notes();
                    }
                }) {
                    tracing::error!("watch: {e}");
                }
            }
            Some(sent) if retry && sent.state == State::Failed => {
                hub.outbox.update(&d.id, |d| {
                    d.state = State::Queued;
                    d.error = None;
                });
                crate::server::outbox::resume(hub, vec![d]);
            }
            Some(_) => {}
            // Not saved: the watch still owes it and hands it over again on a later drain.
            None => match hub.outbox.add(d.clone()) {
                Ok(_) => crate::server::outbox::resume(hub, vec![d]),
                Err(e) => tracing::warn!("watch: wake {} not queued: {e:#}", d.id),
            },
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "watches_tests.rs"]
mod tests;

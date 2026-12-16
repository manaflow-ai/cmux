//! The hub's side of `usage_stats.rs`: which chats are read, when, and where the
//! result goes (`SessionSummary.usageStats`).
//!
//! A pass reads every Claude Code and Codex chat that is open or changed in the
//! last day, on one blocking thread, from where the last pass ended. A chat whose harness
//! profile declares `no_model = true` (a bench or probe agent) is read as zero tokens, no
//! records read. It finds them among the
//! live chats and the kept list order's rows of the last day (`list_order.rs`), never by a walk
//! of every chat: a god daemon's 110,000 closed chats cost a first pass 161 ms. No timer runs:
//! a session list that asks for usage (`usage: true`: `acpmux ls --wide`, `--json`, Session
//! Info's usage read) or an info read starts a pass at most every [`REFRESH_EVERY_MS`] (sooner
//! when a turn ended or a transcript changed since), and a turn's end reads its own chat only;
//! one pass at a time. A plain list reads nothing, and its rows carry what the last pass found.
//!
//! What a pass found is kept in a tag cache (`cmux-tag-cache`, hq#13932), keyed by the chat and
//! tagged with it ([`UsageTag::Chat`], invalidated by its turn's end) and its harness transcript
//! ([`UsageTag::Transcript`], invalidated by the chat index's file watch when it sees the file
//! change). A read serves what is cached, fresh or stale, at once, and the pass that brings it up
//! to date runs behind it (stale-while-revalidate, one at a time): only a read before any whole
//! pass finished waits for one, at most [`READ_WAIT`]. A pass ends when every chat's new lines
//! are read (at most 64 MiB a file); nothing outlives it but each chat's offsets, minute buckets
//! and stats, and a closed or purged chat's go on the next pass.
//!
//! Each chat's tracker is saved to `usage-trackers/<id>.json` beside the session store at most
//! once a minute when it read anything ([`Tracker::save_if_due`]), and a daemon's first read of a
//! chat starts from its saved one: a restart reads on from where the last daemon stopped, so its
//! counts are known on its first pass. A saved tracker of a chat no pass reads goes with the
//! hourly sweep ([`sweep_saved`]).
//!
//! Before the first whole pass finishes, a daemon's first read also seeds the stats of each chat
//! whose saved tracker read every file to its present end ([`Tracker::settled`]): no file was
//! written since, so those counts are the truth without reading a transcript, and a host too
//! loaded for its first pass to finish in [`READ_WAIT`] still answers them. A chat whose
//! transcript grew since its save waits for the pass, as before.

use super::{Hub, Session};
use crate::protocol::session::UsageStats;
use crate::store::{SessionMeta, SessionStatus};
use crate::usage_stats::{DAY_MS, HOUR_MS, Models, Source, Tracker};
use cmux_chat_index::{AdapterKind, ChatChange, ChatKey};
use cmux_tag_cache::{Stamp, TagCache};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

/// The mux record of a chat's usage after one of its turns (`read_usage`).
pub const RECORD_KIND: &str = "usage_stats";
/// The least time between the starts of two passes a read starts.
const REFRESH_EVERY_MS: u64 = 5_000;
/// How long a read before any whole pass finished waits for one; past that it answers with
/// what is cached and the pass ends on its own.
const READ_WAIT: Duration = Duration::from_millis(750);
/// How many chats' stats are kept: a pass reads the live chats and those of the last day.
const USAGE_ENTRIES: usize = 16_384;
/// How long a pass reuses a chat's launch env ([`Hub::launch_env`]) before building it again.
/// Building it is a whole spawn profile: Settings, preset, vault and sign-in reads, and the hub
/// host's DNS lookup on a joined machine. Every pass (every 5 s while transcripts change) built it
/// for every live chat, so a lane host with 50 chats spun its daemon at 50-190% CPU across tokio
/// workers (cmux#64924 to here, 2026-11-29). A running agent's home is the one it was spawned
/// with, so a kept env is no less true; the bound only lets a Settings change reach chats that
/// have not started yet.
const LAUNCH_ENV_TTL_MS: u64 = 10 * 60_000;

/// A chat's launch env as a pass last built it: what it was built from, when, and the env
/// (none when its spawn would refuse).
type LaunchEnv = Option<(bool, BTreeMap<String, String>)>;

/// The Claude Code autocompact window the settings name
/// ([`crate::harness_limits::claude_autocompact_window`]), read once a pass. Each chat's source
/// read it, so a pass read and parsed the settings file once per Claude chat it read: on a
/// heavy daemon host most of a pass's CPU (992 of the 1,388 samples `refresh_usage_stats` held
/// in a 30 s sample of its daemon, 2026-12-06). Leo, 2026-12-06: "how can we optimize those random
/// errant processes? let's examine them".
struct AutocompactWindow(Option<(&'static str, String)>);

impl AutocompactWindow {
    fn read() -> Self {
        Self(crate::harness_limits::claude_autocompact_window())
    }
}

/// The parts of a chat's metadata its launch env is built from that change after it is made: a
/// change to any of them builds it again before [`LAUNCH_ENV_TTL_MS`].
#[derive(Clone, Debug, PartialEq, Eq)]
struct LaunchKey {
    harness: String,
    cwd: PathBuf,
    remote_origin: bool,
    preset: Option<String>,
    model_request: Option<String>,
    credential_connection: Option<String>,
    session_env: BTreeMap<String, String>,
}

impl LaunchKey {
    fn of(m: &SessionMeta) -> Self {
        Self {
            harness: m.harness.clone(),
            cwd: m.cwd.clone(),
            remote_origin: m.remote_origin,
            preset: m.preset.clone(),
            model_request: m.model_request.clone(),
            credential_connection: m.credential_connection.clone(),
            session_env: m.session_env.clone(),
        }
    }
}

/// What a chat's stats were read from: an invalidation of either leaves them stale.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) enum UsageTag {
    /// The acpmux chat, by id: its turn ended.
    Chat(String),
    /// Its harness's transcript, by the chat index's key: the file watch saw it change.
    Transcript(ChatKey),
}

/// Each chat's last stats, in the tag cache, and the ids written (the cache has no walk; a
/// whole pass's prune walks these).
pub(crate) struct UsageStatsCache {
    cache: TagCache<String, UsageStats, UsageTag>,
    keys: HashSet<String>,
}

impl Default for UsageStatsCache {
    fn default() -> Self {
        Self { cache: TagCache::new(USAGE_ENTRIES), keys: HashSet::new() }
    }
}

impl UsageStatsCache {
    /// The chat's stats, fresh or stale: a read draws what is cached.
    pub(crate) fn get(&self, id: &str) -> Option<&UsageStats> {
        self.cache.get(id).value()
    }

    /// The chat's stats only while no tag of theirs was invalidated since they were read.
    #[cfg(test)]
    pub(crate) fn fresh(&self, id: &str) -> Option<&UsageStats> {
        self.cache.get(id).fresh()
    }

    pub(crate) fn invalidate(&mut self, tag: UsageTag) {
        self.cache.invalidate(tag);
    }

    /// Writes `stats` for `id` as of `read`, a stamp taken before they were read.
    fn insert_at(&mut self, id: String, stats: UsageStats, tags: Vec<UsageTag>, read: Stamp) {
        self.keys.insert(id.clone());
        self.cache.insert_at(id, stats, tags, read);
    }

    /// Drops `id`'s stats; whether any were kept.
    fn remove(&mut self, id: &str) -> bool {
        self.keys.remove(id);
        self.cache.remove(id).is_some()
    }

    #[cfg(test)]
    pub(crate) fn insert_for_test(&mut self, id: &str, stats: UsageStats) {
        let tags = vec![UsageTag::Chat(id.to_owned())];
        let now = self.cache.stamp();
        self.insert_at(id.to_owned(), stats, tags, now);
    }
}

/// The chat index's key of a source's transcript: what its file watch names.
fn transcript_key(source: &Source) -> Option<ChatKey> {
    let harness = match source.family.as_str() {
        "claude" => AdapterKind::ClaudeCode,
        "codex" => AdapterKind::Codex,
        _ => return None,
    };
    Some(ChatKey { harness, session_id: source.agent_session_id.clone() })
}

pub(crate) struct UsageCache {
    trackers: Arc<StdMutex<HashMap<String, Tracker>>>,
    /// Where each chat's tracker is saved, beside the session store; none for a memory store.
    saved: Option<Arc<Path>>,
    /// When the last sweep of saved trackers ran ([`sweep_saved`]).
    swept_at: Arc<std::sync::atomic::AtomicU64>,
    pub(crate) stats: Arc<StdMutex<UsageStatsCache>>,
    /// Held for a pass, with when the last one started: a read that comes
    /// meanwhile waits for it instead of reading the stats it is about to replace.
    pass: tokio::sync::Mutex<u64>,
    /// A turn ended or a transcript changed since the last pass began: the next read reads,
    /// however soon.
    dirty: AtomicBool,
    /// A whole pass finished: a read serves the cache from then on, and never waits.
    warm: Arc<AtomicBool>,
    /// A pass started behind a read is queued or running: another read starts none.
    behind: AtomicBool,
    /// The cold read's seed from the saved trackers started ([`Hub::seed_usage_from_saved`]):
    /// it runs once a daemon.
    seeded: AtomicBool,
    /// The catalog's prices and windows, built once per catalog in use: every turn's end reads
    /// its chat's usage, and rebuilding them from the whole catalog each time was 8.5% of a
    /// host's CPU in a 2,000-chat prompt burst (coord-sim fan-in ramp, 2026-11-25).
    models: StdMutex<Option<(Arc<crate::catalog::Catalog>, Arc<Models>)>>,
    /// Each chat's launch env, kept [`LAUNCH_ENV_TTL_MS`] ([`Hub::usage_launch_env`]); a whole
    /// pass drops the chats it no longer reads.
    launch_envs: StdMutex<HashMap<String, (LaunchKey, u64, LaunchEnv)>>,
    /// The evicted chats of the last day a pass reads, by id: each one's source, built once
    /// from its stored metadata while its row is the same (`updatedAt`), none when a pass does
    /// not read it ([`Hub::reads_usage`]).
    evicted: StdMutex<HashMap<String, EvictedSource>>,
    /// How many launch envs were built (a test counts the passes that built none).
    #[cfg(test)]
    launch_envs_built: std::sync::atomic::AtomicU64,
    /// How many whole passes ran, and how many chats the last one read: a gate's timed pass is
    /// one that ran, over the sources it says.
    #[cfg(test)]
    passes: std::sync::atomic::AtomicU64,
    #[cfg(test)]
    sources_read: std::sync::atomic::AtomicUsize,
    /// How long each pass's read takes on top of its own (a slow reader's stub).
    #[cfg(test)]
    read_delay_ms: std::sync::atomic::AtomicU64,
    /// The pass clock's fixed time, none (0) for the wall clock: a test that injects stats
    /// keeps a pass from coming due however slow its host runs ([`Hub::usage_pass_now`]).
    #[cfg(test)]
    pass_clock_ms: std::sync::atomic::AtomicU64,
}

impl Default for UsageCache {
    fn default() -> Self {
        Self {
            trackers: Arc::default(),
            saved: None,
            swept_at: Arc::default(),
            stats: Arc::new(StdMutex::new(UsageStatsCache::default())),
            pass: tokio::sync::Mutex::new(0),
            dirty: AtomicBool::new(false),
            warm: Arc::new(AtomicBool::new(false)),
            behind: AtomicBool::new(false),
            seeded: AtomicBool::new(false),
            models: StdMutex::new(None),
            launch_envs: StdMutex::new(HashMap::new()),
            evicted: StdMutex::new(HashMap::new()),
            #[cfg(test)]
            launch_envs_built: Default::default(),
            #[cfg(test)]
            passes: Default::default(),
            #[cfg(test)]
            sources_read: Default::default(),
            #[cfg(test)]
            read_delay_ms: Default::default(),
            #[cfg(test)]
            pass_clock_ms: Default::default(),
        }
    }
}

impl UsageCache {
    /// A cache whose trackers are saved in `dir` and read back from it (none: kept in memory).
    pub(crate) fn saved_in(dir: Option<PathBuf>) -> Self {
        Self { saved: dir.map(Arc::from), ..Self::default() }
    }

    fn stats(&self) -> std::sync::MutexGuard<'_, UsageStatsCache> {
        self.stats.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// An evicted chat as a pass reads it: what it was built from, its source, and the window its
/// harness reported ([`Hub::usage_stats_of`]'s).
struct EvictedSource {
    updated_at: u64,
    source: Option<Source>,
    size: Option<u64>,
}

/// How often a whole pass removes the saved trackers of chats no pass reads.
const SWEEP_EVERY_MS: u64 = HOUR_MS;

/// Where chat `id`'s tracker is saved in `dir`; none for an id that is not a plain name.
pub(super) fn saved_path(dir: &Path, id: &str) -> Option<PathBuf> {
    let plain =
        !id.is_empty() && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    plain.then(|| dir.join(format!("{id}.json")))
}

/// Removes from `dir` the saved trackers of chats not in `listed` (a whole pass's chats: closed a
/// day ago, or purged), as the pass drops their trackers ([`prune_unlisted`]); only the files
/// [`saved_path`] names. Returns how many went.
pub(super) fn sweep_saved(dir: &Path, listed: &HashSet<&str>) -> usize {
    let Ok(entries) = std::fs::read_dir(dir) else { return 0 };
    let mut gone = 0;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(id) = name.to_str().and_then(|n| n.strip_suffix(".json")) else { continue };
        if listed.contains(id) || saved_path(dir, id).is_none() {
            continue;
        }
        if crate::home_fs::remove_file(entry.path()).is_ok() {
            gone += 1;
        }
    }
    gone
}

/// Drops the trackers and stats ids of chats not in `sources` (a whole pass's chats): closed a
/// day ago or purged. A chat still listed keeps what the last pass found until a pass finds more.
/// Returns the chats whose stats went. A set of the listed ids: one lookup per chat, where a
/// walk of every source per chat cost N x N (~9 million compares with 3,000 chats).
/// The harness whose transcripts a chat of `family` writes: Claude Code's for `claude` and a
/// profile named for a Claude Code wrapper (`claude-sr2`, `claude-sr2-pipe` declare
/// `family = "claude-sr2"` and run Claude Code, which writes its own transcript), Codex's for
/// `codex` and a profile named for a Codex wrapper (`codex-review-box` declares
/// `family = "codex-review-box"` and runs Codex in a box); None for any other family, whose
/// usage nothing here reads. Before this, a `claude-sr2` chat had no `usageStats`, so its
/// machine read as unmetered, and so did a `codex-review-box` reviewer's.
pub(super) fn transcript_family(family: &str) -> Option<&'static str> {
    match family {
        f if f == "codex" || f.starts_with("codex-") || f.starts_with("codex_") => Some("codex"),
        f if f == "claude" || f.starts_with("claude-") || f.starts_with("claude_") => {
            Some("claude")
        }
        _ => None,
    }
}

/// The source family of a chat whose harness calls no model (`Config::runs_no_model`: a
/// profile that declares `no_model = true`, the built-in `chief`), so a pass reads no records for it and writes
/// zero tokens ([`no_model_stats`]), stamped like any chat's. Before this, a `benchecho`,
/// delivery-probe or Chief chat had no `usageStats` at all, and its machine read as unmetered.
pub(super) const NO_MODEL_FAMILY: &str = "no-model";

/// What a no-model chat spent and holds: nothing, as of `now`. Counts are 0 and the per-model
/// maps empty, not null: a null reads as "not measured".
pub(super) fn no_model_stats(source: &Source, now: u64) -> UsageStats {
    UsageStats {
        launcher: source.argv.as_deref().and_then(crate::usage_stats::launcher),
        autocompact: crate::protocol::session::Autocompact::Uncapped,
        autocompact_cap: None,
        context_tokens: Some(0),
        context_window: None,
        compactions24h: Some(0),
        subagents_live: Some(0),
        subagents1h: Some(0),
        subagents24h: Some(0),
        tokens24h: Some(0),
        tokens_by_model1h: Some(Default::default()),
        tokens_by_model_previous_utc_hour: Some(Default::default()),
        cache_read_by_model1h: Some(Default::default()),
        cache_read_by_model_previous_utc_hour: Some(Default::default()),
        cost_usd24h: Some(0.0),
        calls24h: Some(0),
        cache_read_share24h: None,
        cost_per_call_usd24h: None,
        unknown_why: None,
        updated_at: now,
    }
}

/// A profile env var naming a folder that holds one Codex home per chat: the chat's rollouts
/// are under `<folder>/<chat id>/sessions/`, so its Codex home is `<folder>/<chat id>`.
/// leo-workspace's codex-review-box sets it: its reviewer runs Codex in a box whose own home is
/// RAM, and the box binds only `<folder>/<chat id>/sessions` of the host's, read and write, so
/// one reviewer sees its own transcripts and nothing else of the host's.
pub(crate) const CODEX_HOMES_PER_CHAT: &str = "ACPMUX_CODEX_HOMES_PER_CHAT";

/// Points a Codex chat's read at its own home when its profile keeps one per chat
/// ([`CODEX_HOMES_PER_CHAT`]): `CODEX_HOME` becomes `<folder>/<chat id>`. A chat id that is
/// not one plain path component leaves the env as it was.
pub(super) fn per_chat_codex_home(env: &mut BTreeMap<String, String>, chat_id: &str) {
    let Some(root) = env.get(CODEX_HOMES_PER_CHAT).filter(|r| !r.is_empty()) else { return };
    let plain = !chat_id.is_empty()
        && chat_id != "."
        && chat_id != ".."
        && !chat_id.contains(['/', '\\', '\0']);
    if plain {
        let home = std::path::Path::new(root).join(chat_id).display().to_string();
        env.insert("CODEX_HOME".to_owned(), home);
    }
}

pub(super) fn prune_unlisted<T>(
    trackers: &mut HashMap<String, T>,
    stats: &HashSet<String>,
    sources: &[(String, Source)],
) -> Vec<String> {
    let listed: HashSet<&str> = sources.iter().map(|(s, _)| s.as_str()).collect();
    trackers.retain(|id, _| listed.contains(id.as_str()));
    stats.iter().filter(|id| !listed.contains(id.as_str())).cloned().collect()
}

impl Hub {
    /// The usage read of a session list or row read that asks for usage (`usage: true`, Session
    /// Info's usage read): what is cached is served at once, and a pass, when one is due, runs
    /// behind it. Only a read before any whole pass finished waits for its pass, at most
    /// [`READ_WAIT`].
    pub(crate) async fn read_usage_for_list(self: &Arc<Self>) {
        if !self.usage_stats.warm.load(Ordering::SeqCst) {
            // The pass runs as its own task, and the read waits on its handle: a read that
            // stops waiting drops only the handle. Dropping the pass itself at the wait left
            // its blocking read writing stats with no row told after it, so a closed row
            // cached meanwhile kept no `usageStats` for good (`read_usage`).
            let hub = self.clone();
            let pass = self
                .scope
                .spawn_named("usage-first-pass", async move { hub.refresh_usage_stats().await });
            // The chats nothing was written to since their save answer at once, whatever the
            // pass takes; one the seed finds after the wait tells its own row.
            let deadline = tokio::time::Instant::now() + READ_WAIT;
            if !self.usage_stats.seeded.swap(true, Ordering::SeqCst) {
                let hub = self.clone();
                let seed = self
                    .scope
                    .spawn_named("usage-seed", async move { hub.seed_usage_from_saved().await });
                let _ = tokio::time::timeout_at(deadline, seed).await;
            }
            let _ = tokio::time::timeout_at(deadline, pass).await;
            return;
        }
        self.revalidate_usage();
    }

    /// Seeds, before any whole pass finished, the stats of each chat a pass may read from its
    /// saved tracker where every file it read is still the length it read it to
    /// ([`Tracker::settled`]): one small file read and a few `stat`s a chat, no transcript read
    /// and no launch env built. A chat that already has stats keeps them, and each seeded chat's
    /// row is told. Its source carries no argv, so its launcher and autocompact read unknown
    /// until the pass reads them.
    pub(crate) async fn seed_usage_from_saved(&self) {
        let Some(dir) = self.usage_stats.saved.clone() else { return };
        let now = crate::store::now_ms();
        let mut seeds = Vec::new();
        for session in self.usage_candidates(now) {
            let m = session.meta();
            if m.status == SessionStatus::Closed && m.updated_at.saturating_add(DAY_MS) < now {
                continue;
            }
            let Some(family) = transcript_family(m.family.as_deref().unwrap_or_default()) else {
                continue;
            };
            let Some(sid) = m.agent_session_id.clone().filter(|s| !s.is_empty()) else { continue };
            let source = Source {
                family: family.to_owned(),
                agent_session_id: sid,
                cwd: m.cwd.clone(),
                created_at: m.created_at,
                argv: None,
                env: Default::default(),
                unprompted: false,
            };
            seeds.push((m.id.clone(), source));
        }
        if seeds.is_empty() {
            return;
        }
        let models = self.usage_models();
        let (trackers, stats) = (self.usage_stats.trackers.clone(), self.usage_stats.stats.clone());
        let task = tokio::task::spawn_blocking(move || {
            let read_at = stats.lock().unwrap_or_else(|e| e.into_inner()).cache.stamp();
            let mut found = Vec::new();
            for (id, source) in &seeds {
                let Some(path) = saved_path(&dir, id) else { continue };
                let Some(mut tracker) = Tracker::load(&path) else { continue };
                let Some(settled) = tracker.settled(source, now, &models) else { continue };
                let mut tags = vec![UsageTag::Chat(id.clone())];
                tags.extend(transcript_key(source).map(UsageTag::Transcript));
                found.push((id.clone(), settled, tags));
                // The pass goes on from this one rather than loading it again; a pass that
                // holds the trackers loads its own.
                if let Ok(mut held) = trackers.try_lock() {
                    held.entry(id.clone()).or_insert(tracker);
                }
            }
            let mut stats = stats.lock().unwrap_or_else(|e| e.into_inner());
            let mut seeded = Vec::new();
            for (id, settled, tags) in found {
                if stats.get(&id).is_none() {
                    stats.insert_at(id.clone(), settled, tags, read_at);
                    seeded.push(id);
                }
            }
            seeded
        });
        let Ok(seeded) = task.await else { return };
        for id in &seeded {
            if let Some(session) = self.session_by_id(id) {
                self.events.row_changed(&session);
            }
        }
    }

    /// Starts a pass behind the read, unless one is queued or running: it runs only when due
    /// ([`Self::refresh_usage_stats`]).
    pub(crate) fn revalidate_usage(self: &Arc<Self>) {
        if self.usage_stats.behind.swap(true, Ordering::SeqCst) {
            return;
        }
        let hub = self.clone();
        self.scope.spawn_named("usage-revalidate", async move {
            hub.refresh_usage_stats().await;
            hub.usage_stats.behind.store(false, Ordering::SeqCst);
        });
    }

    /// Follows the chat index's changes (`chats/watch.rs`, its file watch): a Claude Code or
    /// Codex transcript that changed leaves its chat's stats stale, and the next read starts a
    /// pass however soon. Ends with the index.
    pub(crate) fn watch_usage_transcripts(self: &Arc<Self>, service: &crate::chats::ChatService) {
        let mut changes = service.subscribe();
        let hub = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("usage-transcripts", async move {
            loop {
                let batch = changes.recv().await;
                let Some(hub) = hub.upgrade() else { return };
                match batch {
                    Ok(batch) => hub.usage_transcripts_changed(batch.iter().map(|c| &c.change)),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                        hub.usage_stats.dirty.store(true, Ordering::SeqCst);
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
                }
            }
        });
    }

    /// Invalidates the transcript tag of each changed Claude Code or Codex chat: one write each.
    pub(crate) fn usage_transcripts_changed<'a>(
        &self,
        changes: impl Iterator<Item = &'a ChatChange>,
    ) {
        let mut any = false;
        let mut stats = self.usage_stats.stats();
        for change in changes {
            let key = match change {
                ChatChange::Upsert { chat } => chat.entry.key(),
                ChatChange::Removed { key } => key.clone(),
            };
            if matches!(key.harness, AdapterKind::ClaudeCode | AdapterKind::Codex) {
                stats.invalidate(UsageTag::Transcript(key));
                any = true;
            }
        }
        drop(stats);
        if any {
            self.usage_stats.dirty.store(true, Ordering::SeqCst);
        }
    }

    /// When a pass would start now: the wall clock, or a test's fixed one.
    fn usage_pass_now(&self) -> u64 {
        #[cfg(test)]
        {
            let fixed = self.usage_stats.pass_clock_ms.load(Ordering::SeqCst);
            if fixed != 0 {
                return fixed;
            }
        }
        crate::store::now_ms()
    }

    /// Reads every chat's usage, after the pass that runs if one does, unless one started in
    /// the last few seconds and no turn ended since.
    pub(crate) async fn refresh_usage_stats(&self) {
        let mut last = self.usage_stats.pass.lock().await;
        let now = self.usage_pass_now();
        let dirty = self.usage_stats.dirty.swap(false, Ordering::SeqCst);
        if !dirty && now.saturating_sub(*last) < REFRESH_EVERY_MS {
            return;
        }
        *last = now;
        self.read_usage(self.usage_candidates(now), true).await;
    }

    /// The chats a whole pass may read: the live ones, and those the kept list order
    /// (`list_order.rs`) places as changed in the last day, once each. Every chat the pass reads
    /// is one of them (an open chat, or a closed one whose `updatedAt` is inside the day), and
    /// the order has every chat's `updatedAt` as it is now: each write of it is told before the
    /// order's next read. Costs the live chats, the rows changed since the order's last read
    /// and those of the last day, never a walk of every chat.
    fn usage_candidates(&self, now: u64) -> Vec<Arc<Session>> {
        let mut candidates = self.live_session_handles();
        let live: HashSet<&str> = candidates.iter().map(|s| s.id.as_str()).collect();
        // A recent row that is live is already a candidate: one lookup, no id copied.
        let recent: Vec<Arc<Session>> = self
            .own_rows_since(now.saturating_sub(DAY_MS))
            .into_iter()
            .filter(|s| !live.contains(s.id.as_str()))
            .collect();
        drop(live);
        candidates.extend(recent);
        candidates
    }

    /// Whether a whole pass reads `m`'s chat, open or changed in the last day: a chat on a
    /// harness of `no_model` (its profile declares no model, so it spends nothing), else a
    /// Claude Code or Codex chat with its agent's session id.
    fn reads_usage(m: &SessionMeta, now: u64, no_model: &HashSet<String>) -> bool {
        !(m.status == SessionStatus::Closed && m.updated_at.saturating_add(DAY_MS) < now)
            && (no_model.contains(&m.harness)
                || ((m.agent_session_id.as_deref().is_some_and(|s| !s.is_empty())
                    || Self::never_ran(m))
                    && transcript_family(m.family.as_deref().unwrap_or_default()).is_some()))
    }

    /// Whether `m`'s chat had turns but its agent never ran any of them: each ended with the
    /// agent process gone before it answered (`agent.exited`, `spawn.failed`, as a launcher
    /// that cannot start or a missing binary), and it carries no conversation from elsewhere.
    /// Claude Code and Codex write their transcript before their first model call, so such a
    /// chat spent nothing: zeros, like [`Self::unprompted`]. A chat with any other turn, whose
    /// transcript is missing, still reads null: that is a path this daemon failed to find.
    fn never_ran(m: &SessionMeta) -> bool {
        m.turn_count > 0
            && m.harness_failures.agent_never_ran(m.turn_count)
            && m.watching.is_none()
            && m.previous_agent_session_ids.is_empty()
            && m.history_from.is_none()
            && m.parent_id.is_none()
    }

    /// Whether `m`'s chat has had no turn and holds no conversation from elsewhere
    /// ([`Source::unprompted`]): a lane started and not yet prompted, whose Claude Code writes
    /// no transcript until its first prompt. Before this, such a chat had no `usageStats` and
    /// its machine read as unmetered for as long as it waited.
    fn unprompted(m: &SessionMeta) -> bool {
        m.turn_count == 0
            && m.watching.is_none()
            && m.previous_agent_session_ids.is_empty()
            && m.history_from.is_none()
            && m.parent_id.is_none()
    }

    /// The harnesses whose chats call no model ([`crate::config::Config::runs_no_model`]).
    async fn no_model_harnesses(&self) -> HashSet<String> {
        let cfg = self.config.read().await;
        cfg.harnesses.keys().filter(|id| cfg.runs_no_model(id)).cloned().collect()
    }

    /// The sources of the chats of `sessions` a pass reads ([`Self::reads_usage`], tested on
    /// each chat's metadata in place); only those are copied. A no-model chat's family is
    /// [`NO_MODEL_FAMILY`]: no records are read for it.
    async fn usage_sources(&self, sessions: &[Arc<Session>], now: u64) -> Vec<(String, Source)> {
        let no_model = self.no_model_harnesses().await;
        let autocompact = AutocompactWindow::read();
        let mut sources = Vec::new();
        for session in sessions {
            if !session.read_meta(|m| Self::reads_usage(m, now, &no_model)) {
                continue;
            }
            let m = session.meta();
            // Tested above on the same chat: a write since may have taken it out.
            if !Self::reads_usage(&m, now, &no_model) {
                continue;
            }
            sources.push((m.id.clone(), self.usage_source(&m, now, &no_model, &autocompact).await));
        }
        sources
    }

    /// The sources of the evicted chats of the last day a whole pass reads: each one built from
    /// its stored metadata once while its row is the same, and only theirs kept. Before this a
    /// chat that left memory (`evict.rs`, ten minutes idle) was read by no pass: one that left
    /// before any pass read it (a stopped chat after a daemon restart) listed no `usageStats` for
    /// good, and one that left with stats lost them at the next pass, which brought it back into
    /// memory to tell its row.
    async fn evicted_usage_sources(&self, now: u64) -> Vec<(String, Source)> {
        let rows = self.evicted_rows_since(now.saturating_sub(DAY_MS));
        let mut kept = std::mem::take(
            &mut *self.usage_stats.evicted.lock().unwrap_or_else(|e| e.into_inner()),
        );
        let no_model =
            if rows.is_empty() { HashSet::new() } else { self.no_model_harnesses().await };
        let autocompact =
            if rows.is_empty() { AutocompactWindow(None) } else { AutocompactWindow::read() };
        let mut next = HashMap::with_capacity(rows.len());
        let mut sources = Vec::new();
        for row in rows {
            let id = row.id();
            let entry = match kept.remove(id) {
                Some(entry) if entry.updated_at == row.updated_at() => entry,
                _ => {
                    let meta = match self.store.load_startup(id) {
                        Ok(Some(m)) if m.id == id && Self::reads_usage(&m, now, &no_model) => {
                            Some(m)
                        }
                        _ => None,
                    };
                    let source = match &meta {
                        Some(m) => Some(self.usage_source(m, now, &no_model, &autocompact).await),
                        None => None,
                    };
                    let size = meta.as_ref().and_then(Self::reported_window);
                    EvictedSource { updated_at: row.updated_at(), source, size }
                }
            };
            if let Some(source) = &entry.source {
                sources.push((id.to_owned(), source.clone()));
            }
            next.insert(id.to_owned(), entry);
        }
        *self.usage_stats.evicted.lock().unwrap_or_else(|e| e.into_inner()) = next;
        sources
    }

    /// The context window `m`'s harness reported, when it did.
    fn reported_window(m: &SessionMeta) -> Option<u64> {
        let size = m.usage.as_ref().and_then(|u| u.get("size")).and_then(Value::as_u64);
        size.filter(|s| *s > 0)
    }

    /// Evicted chat `id`'s stats as its row lists them: the last pass's, with the window its
    /// harness reported; no harness process runs, so none of its subagents does.
    pub(super) fn evicted_usage_stats(&self, id: &str) -> Option<UsageStats> {
        let mut stats = self.usage_stats.stats().get(id).cloned()?;
        let evicted = self.usage_stats.evicted.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(size) = evicted.get(id).and_then(|e| e.size) {
            stats.context_window = Some(size);
        }
        stats.subagents_live = Some(0);
        Some(stats)
    }

    /// The source a pass reads `m`'s chat by, which it reads ([`Self::reads_usage`]).
    async fn usage_source(
        &self,
        m: &SessionMeta,
        now: u64,
        no_model: &HashSet<String>,
        autocompact: &AutocompactWindow,
    ) -> Source {
        let argv = m.spawn_argv.clone().filter(|_| m.watching.is_none());
        // A chat whose agent never ran and never named its session has no transcript to
        // look for: zeros, read as a no-model chat's.
        let no_session = m.agent_session_id.as_deref().is_none_or(str::is_empty);
        if no_model.contains(&m.harness) || (no_session && Self::never_ran(m)) {
            return Source {
                family: NO_MODEL_FAMILY.to_owned(),
                agent_session_id: m.agent_session_id.clone().unwrap_or_default(),
                cwd: m.cwd.clone(),
                created_at: m.created_at,
                argv,
                env: Default::default(),
                unprompted: false,
            };
        }
        let family = transcript_family(m.family.as_deref().unwrap_or_default())
            .unwrap_or_default()
            .to_owned();
        let sid = m.agent_session_id.clone().unwrap_or_default();
        // Where its agent writes: the env its spawn builds ([`Hub::launch_env`]), else (a
        // spawn that would refuse now) its profile's, preset's and chat's own.
        let (claude_stdio, mut env) = match self.usage_launch_env(m, now).await {
            Some(launch) => launch,
            None => {
                let (claude_stdio, mut env) = self.harness_env(m).await;
                for (k, v) in self.config.read().await.defaults_for(&m.harness).env {
                    env.entry(k).or_insert(v);
                }
                (claude_stdio, crate::route_account::spawn_env(m, env))
            }
        };
        if family == "codex" {
            per_chat_codex_home(&mut env, &m.id);
        }
        // Only an argv this daemon started it with says how it runs: a watched chat runs in
        // another app, and one never started here (adopted, revived) ran with unknown flags.
        let mut source = Source {
            family,
            agent_session_id: sid,
            cwd: m.cwd.clone(),
            created_at: m.created_at,
            argv,
            env,
            unprompted: Self::unprompted(m) || Self::never_ran(m),
        };
        // The window acpmux started it with when the person set none and the settings name
        // one (`harness_limits::lift_claude`).
        if claude_stdio
            && let Some((key, value)) = autocompact.0.clone()
            && crate::usage_stats::claude_autocompact_unset(&source)
        {
            source.env.insert(key.into(), value);
        }
        source
    }

    /// `m`'s launch env for a pass: the one kept for it, else [`Hub::launch_env`] built and kept
    /// ([`LAUNCH_ENV_TTL_MS`]).
    async fn usage_launch_env(&self, m: &SessionMeta, now: u64) -> LaunchEnv {
        let key = LaunchKey::of(m);
        {
            let kept = self.usage_stats.launch_envs.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((of, at, env)) = kept.get(&m.id)
                && *of == key
                && now.saturating_sub(*at) < LAUNCH_ENV_TTL_MS
            {
                return env.clone();
            }
        }
        let env = self.launch_env(m).await;
        #[cfg(test)]
        self.usage_stats.launch_envs_built.fetch_add(1, Ordering::SeqCst);
        self.usage_stats
            .launch_envs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(m.id.clone(), (key, now, env.clone()));
        env
    }

    /// Reads one chat's usage and leaves it to run: its turn ended, so its spend changed. The
    /// next list that asks for usage reads too, however soon, so it never misses this turn.
    /// [`Models`] of the catalog in use, rebuilt only when the catalog is replaced (a new
    /// catalog is a new `Arc`; the one held here keeps its address from being reused).
    fn usage_models(&self) -> Arc<Models> {
        let catalog = self.catalog.current();
        let mut held = self.usage_stats.models.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((of, models)) = held.as_ref()
            && Arc::ptr_eq(of, &catalog)
        {
            return models.clone();
        }
        let models = Arc::new(Models::from_catalog(&catalog));
        *held = Some((catalog, models.clone()));
        models
    }

    pub(crate) fn refresh_usage_stats_of(self: &Arc<Self>, session: &Arc<Session>) {
        // Its stats are stale until this read writes them: one write, whatever is cached.
        self.usage_stats.stats().invalidate(UsageTag::Chat(session.id.clone()));
        self.usage_stats.dirty.store(true, Ordering::SeqCst);
        let (hub, session) = (self.clone(), session.clone());
        tokio::spawn(async move {
            let _pass = hub.usage_stats.pass.lock().await;
            hub.read_usage(vec![session], false).await;
        });
    }

    /// Reads `sessions`' records on a blocking thread; `whole`: they are every chat a pass may
    /// read ([`Self::usage_candidates`]), so a chat not read (closed a day ago, purged) loses
    /// its tracker and stats. When any chat's stats changed (but for `updatedAt`) the next
    /// session list is built anew; a turn's own read (not `whole`) records its chat's as a mux
    /// `usage_stats` record, which watchers hear as `_acpmux/session_changed`.
    async fn read_usage(&self, sessions: Vec<Arc<Session>>, whole: bool) {
        let now = crate::store::now_ms();
        let mut sources = self.usage_sources(&sessions, now).await;
        if whole {
            sources.extend(self.evicted_usage_sources(now).await);
        }
        if whole {
            let listed: HashSet<&str> = sources.iter().map(|(id, _)| id.as_str()).collect();
            self.usage_stats
                .launch_envs
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .retain(|id, _| listed.contains(id.as_str()));
        }
        #[cfg(test)]
        if whole {
            self.usage_stats.sources_read.store(sources.len(), Ordering::SeqCst);
            self.usage_stats.passes.fetch_add(1, Ordering::SeqCst);
        }
        // Only a turn's own read keeps its chat's handle, to announce it; a whole pass resolves
        // what changed in the session map, so it builds no map of its candidates.
        let own = if whole { Vec::new() } else { sessions };
        let models = self.usage_models();
        let cache = &self.usage_stats;
        let (trackers, stats) = (cache.trackers.clone(), cache.stats.clone());
        // A read that stops waiting lets the pass go on; the trackers' lock keeps passes apart.
        #[cfg(test)]
        let delay = Duration::from_millis(cache.read_delay_ms.load(Ordering::SeqCst));
        let warm = cache.warm.clone();
        let (saved, swept_at) = (cache.saved.clone(), cache.swept_at.clone());
        let pass = tokio::task::spawn_blocking(move || {
            let mut trackers = trackers.lock().unwrap_or_else(|e| e.into_inner());
            // Taken before the files are read: a turn's end or a transcript change meanwhile
            // leaves what this read writes stale (`TagCache::insert_at`).
            let read_at = stats.lock().unwrap_or_else(|e| e.into_inner()).cache.stamp();
            #[cfg(test)]
            std::thread::sleep(delay);
            let mut fresh = Vec::with_capacity(sources.len());
            for (id, source) in &sources {
                if source.family == NO_MODEL_FAMILY {
                    let found = no_model_stats(source, crate::store::now_ms());
                    fresh.push((id.clone(), found, vec![UsageTag::Chat(id.clone())]));
                    continue;
                }
                let path = saved.as_deref().and_then(|dir| saved_path(dir, id));
                // A chat this daemon has not read yet goes on from what the last one saved.
                let tracker = trackers
                    .entry(id.clone())
                    .or_insert_with(|| path.as_deref().and_then(Tracker::load).unwrap_or_default());
                let now = crate::store::now_ms();
                // An unprompted chat, or one whose agent never ran, with no transcript spent
                // nothing: zeros, tagged by the
                // transcript it will write, so its first turn's records are read at once.
                let found = tracker
                    .refresh(source, now, &models)
                    .or_else(|| source.unprompted.then(|| no_model_stats(source, now)));
                if let Some(path) = &path {
                    tracker.save_if_due(path, now);
                }
                if let Some(found) = found {
                    let mut tags = vec![UsageTag::Chat(id.clone())];
                    tags.extend(transcript_key(source).map(UsageTag::Transcript));
                    fresh.push((id.clone(), found, tags));
                }
            }
            let mut stats = stats.lock().unwrap_or_else(|e| e.into_inner());
            let same = |a: &UsageStats, b: &UsageStats| {
                a.updated_at / HOUR_MS == b.updated_at / HOUR_MS
                    && UsageStats { updated_at: 0, ..a.clone() }
                        == UsageStats { updated_at: 0, ..b.clone() }
            };
            let changed: Vec<String> = fresh
                .iter()
                .filter(|(id, new, _)| stats.get(id).is_none_or(|old| !same(old, new)))
                .map(|(id, _, _)| id.clone())
                .collect();
            let mut gone = Vec::new();
            if whole {
                gone = prune_unlisted(&mut *trackers, &stats.keys, &sources);
                gone.retain(|id| stats.remove(id));
                let now = crate::store::now_ms();
                let last = swept_at.load(Ordering::SeqCst);
                if let Some(dir) = saved.as_deref()
                    && now >= last.saturating_add(SWEEP_EVERY_MS)
                {
                    swept_at.store(now, Ordering::SeqCst);
                    let listed: HashSet<&str> = sources.iter().map(|(id, _)| id.as_str()).collect();
                    sweep_saved(dir, &listed);
                }
            }
            // A turn's own read announces its chat's whether or not a list's pass read the
            // turn first, so every turn's end is followed by its usage.
            let announce: Vec<(String, UsageStats)> = if whole {
                Vec::new()
            } else {
                fresh.iter().map(|(id, found, _)| (id.clone(), found.clone())).collect()
            };
            for (id, found, tags) in fresh {
                stats.insert_at(id, found, tags, read_at);
            }
            if whole {
                warm.store(true, Ordering::SeqCst);
            }
            let changed: Vec<String> = changed.into_iter().chain(gone).collect();
            (changed, announce)
        });
        let Ok((changed, announce)) = pass.await else { return };
        // Only the chats whose stats changed or went: their rows, not every closed row. Each is
        // found in the session map (one lookup a chat): a chat pruned for age is there and tells
        // its own row. An evicted one gets its row again with its stats (`evict.rs`), and stays
        // out of memory: a lookup that brought it back cost a read of its metadata and a session
        // each pass. Only an evicted or purged one makes every closed row stale, once.
        let mut stale = false;
        for id in &changed {
            let live = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(id).cloned();
            match live {
                Some(session) => self.events.row_changed(&session),
                None => {
                    let stats = self.evicted_usage_stats(id);
                    self.set_evicted_usage(id, stats.as_ref());
                    stale = true;
                }
            }
        }
        if stale {
            self.events.all_rows_stale();
        }
        for (id, stats) in announce {
            if let Some(session) = own.iter().find(|s| s.id == id) {
                let stats = serde_json::to_value(stats).unwrap_or_default();
                self.append(session, "mux", RECORD_KIND, stats);
            }
        }
    }

    /// The last pass's stats for a chat, with what the hub itself knows over them:
    /// the window its harness reported, and the background subagents it follows.
    pub(super) fn usage_stats_of(&self, session: &Session, m: &SessionMeta) -> Option<UsageStats> {
        // Fresh or stale: a stale entry is drawn at once while the pass behind the read reads it.
        let mut stats = self.usage_stats.stats().get(&m.id).cloned()?;
        let size = m.usage.as_ref().and_then(|u| u.get("size")).and_then(Value::as_u64);
        if let Some(size) = size.filter(|s| *s > 0) {
            stats.context_window = Some(size);
        }
        // The background subagents the hub follows (`subagents.rs`): a Codex child, which its
        // rollout does not name, and a Claude one its transcript has not shown yet.
        let followed = session.subagents.try_lock().ok().map(|t| t.background_running() as u64);
        let family = transcript_family(m.family.as_deref().unwrap_or_default());
        stats.subagents_live = match (family, stats.subagents_live, followed) {
            (_, Some(read), Some(followed)) => Some(read.max(followed)),
            (Some("codex"), None, followed) => followed,
            (_, read, _) => read,
        };
        // No harness process runs, so none of its subagents does.
        if matches!(
            m.status,
            SessionStatus::Closed | SessionStatus::Disconnected | SessionStatus::Idle
        ) {
            stats.subagents_live = Some(0);
        }
        Some(stats)
    }
}

#[cfg(test)]
impl Hub {
    /// Fixes the pass clock at now: after the first pass, no pass comes due by time alone,
    /// however long the test's host takes; a turn's end ([`Self::usage_pass_due_for_test`])
    /// still runs one.
    pub(crate) fn fix_usage_pass_clock_for_test(&self) {
        self.usage_stats.pass_clock_ms.store(crate::store::now_ms(), Ordering::SeqCst);
    }

    /// The next read runs a pass however soon, as after a turn's end.
    pub(crate) fn usage_pass_due_for_test(&self) {
        self.usage_stats.dirty.store(true, Ordering::SeqCst);
    }

    /// The candidates both ways, each timed in µs: as #43807 deduped them (a set of every
    /// candidate's id, each id copied) and as now (a set of the live ids); and how many.
    pub(crate) fn usage_candidates_both_for_test(&self) -> (u128, u128, usize) {
        let now = crate::store::now_ms();
        let at = std::time::Instant::now();
        let mut seen = HashSet::new();
        let mut copied = Vec::new();
        let recent = self.own_rows_since(now.saturating_sub(DAY_MS));
        for session in self.live_session_handles().into_iter().chain(recent) {
            if seen.insert(session.id.clone()) {
                copied.push(session);
            }
        }
        let copied_us = at.elapsed().as_micros();
        let at = std::time::Instant::now();
        let candidates = self.usage_candidates(now);
        let live_us = at.elapsed().as_micros();
        assert_eq!(copied.len(), candidates.len(), "the same candidates both ways");
        (copied_us, live_us, candidates.len())
    }

    /// Each pass's read takes `ms` longer from now on.
    pub(crate) fn slow_usage_reads_for_test(&self, ms: u64) {
        self.usage_stats.read_delay_ms.store(ms, Ordering::SeqCst);
    }

    /// How many launch envs the passes built, and how many are kept.
    pub(crate) fn usage_launch_envs_for_test(&self) -> (u64, usize) {
        let cache = &self.usage_stats;
        let kept = cache.launch_envs.lock().unwrap_or_else(|e| e.into_inner()).len();
        (cache.launch_envs_built.load(Ordering::SeqCst), kept)
    }

    /// How many whole passes ran, and how many chats the last one read.
    pub(crate) fn usage_passes_for_test(&self) -> (u64, usize) {
        let cache = &self.usage_stats;
        (cache.passes.load(Ordering::SeqCst), cache.sources_read.load(Ordering::SeqCst))
    }
}

#[path = "purged_spend.rs"]
mod purged_spend;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "usage_view_tests.rs"]
mod tests;

#[cfg(test)]
impl Hub {
    /// Sets `id`'s stats as a pass that found them does: kept, and its row told changed.
    pub(crate) fn set_usage_stats_for_test(&self, id: &str, stats: UsageStats) {
        self.usage_stats.stats.lock().unwrap_or_else(|e| e.into_inner()).insert_for_test(id, stats);
        if let Some(session) = self.session_by_id(id) {
            self.events.row_changed(&session);
        }
    }
}

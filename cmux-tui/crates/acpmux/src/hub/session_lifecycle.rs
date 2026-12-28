//! Part of `Hub`; see `hub/mod.rs`. A done chat's lifecycle: archived, cold, then offloaded.
//!
//! Leo, 2026-11-27: "if things are completed/idle we should just be moving them off to r2 if we
//! really want to keep the session histories and whatnot".
//!
//! With `agents.chats.lifecycle` true (off by default; the fleet turns it on), a pass
//! [`FIRST_PASS_AFTER`] after the daemon read its chats, then every [`PASS_EVERY`], and
//! [`CLOSE_GRACE`] after any chat closes, takes every done chat through three steps that already
//! exist: the `archived` tag with `archivedBy=lifecycle` (off the lists, `inactive_archive.rs`),
//! the cold archive (`cold_archive.rs`), then the offload to cloud history when it is set up
//! (`cloud_offload.rs`'s store call, which uploads, reads back, and only then replaces `cold.zst`
//! with its stub; with no cloud history nothing leaves this disk and nothing is removed). Each
//! chat a pass takes is one line of `lifecycle.jsonl` in the acpmux home.
//!
//! Done ([`Hub::lifecycle_done`]) is closed (a close record, or the closed status), or idle since
//! its last turn ended (`lastTurn.endedAt`, else `createdAt`; never `updatedAt`, which every tag
//! and peer write moves) for `agents.chats.lifecycleIdleHours` (default 24). Never done while:
//! something runs or waits in it (the inactive archive's `archive_held`, an agent, a host, a
//! client), it holds a lease (`acpmux.sessionHold=on`, `fleet-pause.held`), its goal is not done,
//! a pull request it opened is still open (not merged or closed by any chat's `gh`, opened within
//! the review queue's window), it is a coordinator (by name, or any live chat reports to it), it
//! is a person's own chat (created by a person, on a person's screen, or with no creator kept:
//! a fork or a chat from before creators were kept, skipped as `no-creator`), or it is pinned,
//! starred, a side chat or an aside.
//!
//! `_acpmux/lifecycle {dryRun?}` (`acpmux daemon lifecycle [--dry-run] [--json]`) runs one pass
//! now, whatever the setting. `acpmux restore ID` brings one back.

use super::*;
use std::collections::{BTreeMap, HashSet};

/// Whether done chats are archived and offloaded on their own.
pub(crate) const SETTING_ON: &str = "agents.chats.lifecycle";
/// After how many hours with no turn an open chat is done.
pub(crate) const SETTING_HOURS: &str = "agents.chats.lifecycleIdleHours";
const DEFAULT_HOURS: u64 = 24;
/// [`super::inactive_archive::ARCHIVED_BY_TAG`]'s value for a chat this pass archived.
pub(crate) const ARCHIVED_BY_LIFECYCLE: &str = "lifecycle";
/// The log of every chat a pass took, in the acpmux home.
pub(crate) const LOG: &str = "lifecycle.jsonl";
const PASS_EVERY: std::time::Duration = std::time::Duration::from_secs(24 * 60 * 60);
const FIRST_PASS_AFTER: std::time::Duration = std::time::Duration::from_secs(60);
/// After a close: its agent exits and its last records land first.
const CLOSE_GRACE: std::time::Duration = std::time::Duration::from_secs(10 * 60);
/// The most chats one pass takes; the rest go on the next.
const PASS_MAX: usize = 200;
/// Takes in a row that left a chat neither cold nor offloaded (its archive refused: `changed`,
/// `busy`, `unread`, no log) after which a pass leaves it, until it runs a turn again.
/// A developer Mac, 2026-12-08..10: 2,750 takes of 415 chats, 2,646 of them not cold, one chat
/// taken 22 times, every 10 minutes (each chat that closed woke a pass after CLOSE_GRACE), and
/// each `changed` one read and compressed the chat's whole log for nothing.
pub(crate) const UNFINISHED_TAKES_MAX: usize = 3;
/// Tags that keep a chat as it is: pinned, starred, side chats and asides.
const KEPT_TAGS: [&str; 5] = ["pinned", "starred", "side", "aside", "lane.pinned"];
/// Lease tags, with the value that holds (None: any value).
const HOLD_TAGS: [(&str, Option<&str>); 2] =
    [(super::session_hold::TAG, Some("on")), ("fleet-pause.held", None)];

/// How long an open chat goes with no turn before it is done; None when the setting is off.
pub(crate) fn idle_after(doc: &Value) -> Option<std::time::Duration> {
    if crate::user_settings::value(doc, SETTING_ON) != Some(Value::Bool(true)) {
        return None;
    }
    Some(idle_hours(doc))
}

fn idle_hours(doc: &Value) -> std::time::Duration {
    let hours = match crate::user_settings::value(doc, SETTING_HOURS) {
        Some(Value::Number(n)) => n.as_u64(),
        Some(Value::String(s)) => {
            let s = s.trim();
            s.strip_suffix('h').unwrap_or(s).parse::<u64>().ok()
        }
        _ => None,
    }
    .filter(|h| *h > 0)
    .unwrap_or(DEFAULT_HOURS);
    std::time::Duration::from_secs(hours.saturating_mul(3600))
}

fn settings_doc() -> Option<Value> {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => Some(doc),
        _ => None,
    }
}

fn idle_after_now() -> Option<std::time::Duration> {
    settings_doc().as_ref().and_then(idle_after)
}

/// What `_acpmux/lifecycle` is asked.
#[derive(Debug, Default, Clone)]
pub struct LifecycleRequest {
    /// Only list what would go.
    pub dry_run: bool,
}

fn has_tag(meta: &SessionMeta, key: &str, now: u64) -> bool {
    meta.tags.get(key).is_some_and(|tag| tag.expires_at.is_none_or(|at| at > now))
}

/// When `meta`'s chat last did anything of its own: its last turn's end, else its start.
pub(crate) fn last_active(meta: &SessionMeta) -> u64 {
    meta.last_turn
        .as_ref()
        .and_then(|t| t.get("endedAt"))
        .and_then(Value::as_u64)
        .unwrap_or(meta.created_at)
}

/// Whether `meta` names a pull request still open: opened (or, with no time kept, created)
/// within the review queue's window, and not merged or closed by this chat or any other
/// (`closed`).
pub(crate) fn open_pull_request(
    meta: &SessionMeta,
    now: u64,
    closed: &dyn Fn(&str) -> bool,
) -> bool {
    meta.pull_requests.iter().any(|url| {
        if meta.closed_pull_requests.iter().any(|c| c == url) || closed(url) {
            return false;
        }
        let at = meta.pull_request_times.get(url).copied().unwrap_or(meta.created_at);
        now.saturating_sub(at) < super::review_queue::PR_WINDOW_MS
    })
}

/// From `lifecycle.jsonl`'s text: for each chat, when a pass took it without making it cold or
/// offloading it (`bytesBefore` 0 and not `offloaded`). A line that does not parse is left out.
pub(crate) fn unfinished_takes(log: &str) -> std::collections::HashMap<String, Vec<u64>> {
    let mut takes: std::collections::HashMap<String, Vec<u64>> = Default::default();
    for line in log.lines() {
        let Ok(row) = serde_json::from_str::<Value>(line) else { continue };
        let (Some(id), Some(at)) = (row["id"].as_str(), row["at"].as_u64()) else { continue };
        let cold = row["bytesBefore"].as_u64().unwrap_or(0) > 0;
        let offloaded = row["offloaded"].as_bool().unwrap_or(false);
        if !cold && !offloaded {
            takes.entry(id.to_owned()).or_default().push(at);
        }
    }
    takes
}

/// Whether a pass gives up on a chat last active at `active` that `takes` (its unfinished takes)
/// already took [`UNFINISHED_TAKES_MAX`] times since.
pub(crate) fn lifecycle_gave_up(takes: Option<&Vec<u64>>, active: u64) -> bool {
    takes.is_some_and(|at| at.iter().filter(|at| **at >= active).count() >= UNFINISHED_TAKES_MAX)
}

/// One chat a pass took: its `lifecycle.jsonl` line and report row.
#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Taken {
    pub id: String,
    pub name: String,
    pub reason: String,
    pub bytes_before: u64,
    pub bytes_after: u64,
    pub offloaded: bool,
    pub at: u64,
}

impl Hub {
    /// The chats any live chat reports to (`lane.reportsTo`): coordinators, never taken.
    fn lifecycle_leaders(&self) -> HashSet<String> {
        self.live_session_handles()
            .iter()
            .filter_map(|s| s.read_meta(|m| m.tags.get(REPORTS_TO_TAG).map(|t| t.value.clone())))
            .collect()
    }

    /// Whether `session` is done (module docs): why (`closed`, `idle-24h`), or why it is kept.
    pub(super) fn lifecycle_done(
        &self,
        session: &Session,
        idle: std::time::Duration,
        now: u64,
        leaders: &HashSet<String>,
        hosted: &HashSet<String>,
    ) -> Result<String, &'static str> {
        let meta = session.meta();
        if meta.pinned
            || super::history_delete::kept_by_person(&meta)
            || KEPT_TAGS.iter().any(|t| has_tag(&meta, t, now))
        {
            return Err("kept");
        }
        if HOLD_TAGS.iter().any(|(key, held)| {
            meta.tags.get(*key).is_some_and(|t| {
                t.expires_at.is_none_or(|at| at > now) && held.is_none_or(|v| t.value == v)
            })
        }) {
            return Err("held");
        }
        if super::idle::cache_compact::coordinator_name(&meta.name)
            || meta.tags.get("role").is_some_and(|t| t.value.contains("coord"))
            || leaders.contains(&session.id)
        {
            return Err("coordinator");
        }
        match meta.created_by.as_ref().map(|c| c.kind) {
            Some(crate::store::CreatorKind::Person) => return Err("person"),
            // A fork, a moved-in chat, or one from before creators were kept: maybe the
            // person's, so kept (`Hub::for_a_person` reads it the same way).
            None => return Err("no-creator"),
            Some(_) if self.shown(session) => return Err("person"),
            Some(_) => {}
        }
        if meta.goal.as_ref().is_some_and(|g| g.status != crate::goal::GoalStatus::Done) {
            return Err("goal");
        }
        if open_pull_request(&meta, now, &|url| self.review_index.pr_closed(url)) {
            return Err("pr");
        }
        if !matches!(meta.status, SessionStatus::Closed | SessionStatus::Idle) {
            return Err("working");
        }
        let no_agent = session.child.try_lock().is_ok_and(|child| child.is_none());
        if !no_agent || hosted.contains(&session.id) {
            return Err("agent");
        }
        if session.attached.load(Ordering::SeqCst) > 0 {
            return Err("attached");
        }
        if self.archive_held_with(session, meta.cold.is_some())
            || session.purging.load(Ordering::SeqCst)
        {
            return Err("working");
        }
        if meta.close.is_some() || meta.status == SessionStatus::Closed {
            return Ok("closed".into());
        }
        let idle_ms = u64::try_from(idle.as_millis()).unwrap_or(u64::MAX);
        if now.saturating_sub(last_active(&meta)) < idle_ms {
            return Err("recent");
        }
        Ok(format!("idle-{}h", idle.as_secs() / 3600))
    }

    /// Whether a pass already took `session` as far as it goes here: archived and cold, and
    /// offloaded when `cloud` (or never offloadable here, such as an archive over the 64 MiB
    /// single-blob cap).
    fn lifecycle_finished(&self, session: &Session, now: u64, cloud: bool) -> bool {
        let (archived, cold) = session.read_meta(|m| {
            (has_tag(m, super::inactive_archive::ARCHIVED_TAG, now), m.cold.clone())
        });
        let Some(cold) = cold else { return false };
        archived
            && self.store.is_cold(&session.id)
            && (!cloud || self.offloaded(session) || self.cold_offload_oversize(&session.id, &cold))
    }

    /// The chat's archive went to cloud history: cold, and no local archive left to offload.
    fn offloaded(&self, session: &Session) -> bool {
        self.store.is_cold(&session.id) && self.store.offloaded(&session.id)
    }

    /// Takes one done chat: archived (unless it is already, by anyone), cold, offloaded when
    /// cloud history is set up. Under its turn lock, and only while still done.
    fn lifecycle_take(
        &self,
        session: &Arc<Session>,
        reason: &str,
        cloud: bool,
        hosted: &HashSet<String>,
    ) -> Result<Taken, &'static str> {
        let now = now_ms();
        let Ok(_turn) = session.turn_lock.try_lock() else { return Err("busy") };
        let archived =
            session.read_meta(|m| has_tag(m, super::inactive_archive::ARCHIVED_TAG, now));
        let archived_now = !archived;
        if archived_now {
            // The tag is a logged record: a cold chat's log comes back first, whole, so the
            // record lands in it, and goes cold again below.
            if session.read_meta(|m| m.cold.clone()).is_some()
                && let Err(e) = self.rehydrate_chat(session)
            {
                tracing::warn!(session = %session.id, "lifecycle: rehydrate: {e:#}");
                return Err("error");
            }
            use super::inactive_archive::{ARCHIVED_BY_TAG, ARCHIVED_TAG};
            let mut set = serde_json::Map::new();
            set.insert(ARCHIVED_TAG.into(), Value::String(now.to_string()));
            set.insert(ARCHIVED_BY_TAG.into(), Value::String(ARCHIVED_BY_LIFECYCLE.into()));
            if let Err(e) = self.set_tags_answered(session, Some(&set), &[], None) {
                tracing::warn!(session = %session.id, "lifecycle: archive: {}", e.message);
                return Err("error");
            }
        } else if !self.store.is_cold(&session.id) && self.cold_held_after_rehydrate(session, now) {
            return Err("rehydrated");
        }
        let (preview, cold_archived_now, cold_skip) = match self
            .cold_archive_chat_at(session, None, hosted, true)
        {
            Ok(preview) => (Some(preview), true, None),
            Err("archived") => (session.read_meta(|m| m.cold.clone()), false, None),
            Err(why) => {
                if archived_now {
                    tracing::info!(session = %session.id, "lifecycle: archived, not cold: {why}");
                } else {
                    tracing::debug!(session = %session.id, "lifecycle: archived, not cold: {why}");
                }
                (None, false, Some(why))
            }
        };
        let (mut bytes_before, mut bytes_after) = if cold_archived_now {
            preview.as_ref().map_or((0, 0), |p| (p.bytes_before, p.bytes_after))
        } else {
            (0, 0)
        };
        let mut offloaded = false;
        let mut offloaded_now = false;
        let mut offload_skip: Option<&'static str> = None;
        if let Some(preview) = preview.as_ref() {
            if !cloud || self.offloaded(session) {
                offloaded = self.offloaded(session);
            } else if self.cold_offload_oversize(&session.id, preview) {
                offload_skip = Some("too large");
                if archived_now || cold_archived_now {
                    tracing::info!(
                        session = %session.id,
                        bytes = preview.bytes_after,
                        limit = cmux_session_cloud::store::MAX_BLOB,
                        "lifecycle: offload skipped (cold archive over 64 MiB blob limit; staying local)"
                    );
                }
            } else {
                match crate::qos::background(|| self.store.offload_cold(&session.id)) {
                    Ok(Some(freed)) => {
                        offloaded = true;
                        offloaded_now = true;
                        if cold_archived_now {
                            bytes_after = bytes_after.saturating_sub(freed);
                        } else {
                            bytes_before = preview.bytes_after;
                            bytes_after = preview.bytes_after.saturating_sub(freed);
                        }
                    }
                    Ok(None) => offloaded = self.offloaded(session),
                    Err(e) if cmux_session_cloud::offload::is_too_large(&e) => {
                        self.note_offload_oversize(&session.id, preview.archived_at);
                        offload_skip = Some("too large");
                        tracing::info!(
                            session = %session.id,
                            "lifecycle: offload skipped (staying local): {e:#}"
                        );
                    }
                    Err(e) => {
                        offload_skip = Some("offload error");
                        tracing::warn!(session = %session.id, "lifecycle: offload: {e:#}");
                    }
                }
            }
        }
        if !archived_now && !cold_archived_now && !offloaded_now {
            return Err(cold_skip.or(offload_skip).unwrap_or("done"));
        }
        Ok(Taken {
            id: session.id.clone(),
            name: session.read_meta(|m| m.name.clone()),
            reason: reason.to_owned(),
            bytes_before,
            bytes_after,
            offloaded,
            at: now_ms(),
        })
    }

    /// One pass at `now` over every chat: the report `{dryRun, idleHours, cloud, archived,
    /// offloaded, bytesBefore, bytesAfter, bytesFreed, chats[], skipped{why: n}}`, and a
    /// `lifecycle.jsonl` line in `log` per chat taken. Blocking (disk and the upload).
    pub(crate) fn lifecycle_pass(
        &self,
        idle: std::time::Duration,
        dry_run: bool,
        log: Option<&std::path::Path>,
    ) -> Value {
        let now = now_ms();
        if let Err(e) = crate::agent_host::load_records(&crate::agent_host::hosts_dir()) {
            tracing::warn!("lifecycle: agent host records: {e:#}");
            return json!({"dryRun": dry_run, "error": format!("agent host records: {e:#}")});
        }
        let hosted = Self::live_host_sessions();
        let leaders = self.lifecycle_leaders();
        let cloud = self.store.cloud_configured();
        let mut sessions = self.session_handles();
        sessions.sort_by_key(|s| s.read_meta(last_active));
        // The log is the memory of past takes, so it holds across daemon starts.
        let unfinished = log
            .and_then(|log| std::fs::read_to_string(log).ok())
            .map(|text| unfinished_takes(&text))
            .unwrap_or_default();
        let (mut archived, mut offloaded, mut before, mut after) = (0u64, 0u64, 0u64, 0u64);
        let mut chats = Vec::new();
        let mut skipped: BTreeMap<String, u64> = BTreeMap::new();
        for session in sessions {
            if self.shutting_down() {
                break;
            }
            if self.lifecycle_finished(&session, now, cloud) {
                *skipped.entry("done".into()).or_default() += 1;
                continue;
            }
            let reason = match self.lifecycle_done(&session, idle, now, &leaders, &hosted) {
                Ok(reason) => reason,
                Err(why) => {
                    *skipped.entry(why.into()).or_default() += 1;
                    continue;
                }
            };
            if lifecycle_gave_up(unfinished.get(&session.id), session.read_meta(last_active)) {
                *skipped.entry("gave up".into()).or_default() += 1;
                continue;
            }
            if archived as usize >= PASS_MAX {
                *skipped.entry("next pass".into()).or_default() += 1;
                continue;
            }
            if dry_run {
                let meta = session.meta();
                let archived_already = has_tag(&meta, super::inactive_archive::ARCHIVED_TAG, now);
                if archived_already
                    && !self.store.is_cold(&session.id)
                    && self.cold_held_after_rehydrate(&session, now)
                {
                    *skipped.entry("rehydrated".into()).or_default() += 1;
                    continue;
                }
                let would_offload = cloud
                    && !meta
                        .cold
                        .as_ref()
                        .is_some_and(|c| self.cold_offload_oversize(&session.id, c));
                archived += 1;
                let bytes = meta.cold.as_ref().map(|c| (c.bytes_before, c.bytes_after));
                before += bytes.map_or(0, |b| b.0);
                after += bytes.map_or(0, |b| b.1);
                if chats.len() < PASS_MAX {
                    chats.push(json!({
                        "id": session.id, "name": meta.name, "reason": reason,
                        "cold": meta.cold.is_some(), "wouldOffload": would_offload,
                    }));
                }
                continue;
            }
            let taken = match self.lifecycle_take(&session, &reason, cloud, &hosted) {
                Ok(taken) => taken,
                Err(why) => {
                    *skipped.entry(why.into()).or_default() += 1;
                    continue;
                }
            };
            archived += 1;
            offloaded += u64::from(taken.offloaded);
            before += taken.bytes_before;
            after += taken.bytes_after;
            if let Some(log) = log
                && let Err(e) = append_line(log, &taken)
            {
                tracing::warn!("lifecycle log {} not written: {e:#}", log.display());
            }
            if chats.len() < PASS_MAX {
                chats.push(serde_json::to_value(&taken).unwrap_or(Value::Null));
            }
        }
        if offloaded > 0
            && let Err(e) = self.store.register_cloud_root()
        {
            tracing::warn!("lifecycle: cloud history root: {e:#}");
        }
        if archived > 0 && !dry_run {
            tracing::info!(
                "lifecycle: {archived} chats archived, {offloaded} offloaded, {before} bytes to {after}"
            );
        }
        json!({
            "dryRun": dry_run,
            "idleHours": idle.as_secs() / 3600,
            "cloud": cloud,
            "archived": archived,
            "offloaded": offloaded,
            "bytesBefore": before,
            "bytesAfter": after,
            "bytesFreed": before.saturating_sub(after),
            "chats": chats,
            "skipped": skipped,
        })
    }

    /// `_acpmux/lifecycle`: one pass now, by the setting's hours (the default's when it is off,
    /// so a person can run one by hand).
    pub async fn lifecycle_now(self: &Arc<Self>, req: LifecycleRequest) -> Result<Value, RpcError> {
        let hub = self.clone();
        tokio::task::spawn_blocking(move || {
            let idle = settings_doc()
                .as_ref()
                .map_or(std::time::Duration::from_secs(DEFAULT_HOURS * 3600), idle_hours);
            let log = crate::config::home().join(LOG);
            hub.lifecycle_pass(idle, req.dry_run, Some(&log))
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))
    }

    /// A chat closed: a pass [`CLOSE_GRACE`] later, when the setting is on.
    pub(super) fn lifecycle_wake(&self) {
        self.lifecycle_wake.notify_one();
    }

    /// The daemon's one lifecycle worker (module docs). While the setting is off, no timer: the
    /// setting is read again when the settings file changes.
    pub(crate) fn lifecycle_worker(self: &Arc<Self>) {
        let weak = Arc::downgrade(self);
        let mut settings = self.settings_changes.subscribe();
        let wake = self.lifecycle_wake.clone();
        self.scope.spawn_until_cancelled("session-lifecycle", async move {
            let mut wait = FIRST_PASS_AFTER;
            loop {
                settings.borrow_and_update();
                let on = tokio::task::spawn_blocking(|| idle_after_now().is_some());
                if !on.await.unwrap_or(false) {
                    if settings.changed().await.is_err() {
                        return;
                    }
                    continue;
                }
                tokio::select! {
                    () = tokio::time::sleep(wait) => wait = PASS_EVERY,
                    () = wake.notified() => {
                        tokio::time::sleep(CLOSE_GRACE).await;
                    }
                    changed = settings.changed() => {
                        if changed.is_err() {
                            return;
                        }
                        continue;
                    }
                }
                let Some(hub) = weak.upgrade() else { return };
                if hub.shutting_down() {
                    return;
                }
                let pass = tokio::task::spawn_blocking(move || {
                    if let Some(idle) = idle_after_now() {
                        let log = crate::config::home().join(LOG);
                        hub.lifecycle_pass(idle, false, Some(&log));
                    }
                });
                if let Err(e) = pass.await {
                    tracing::warn!("lifecycle pass: {e}");
                }
            }
        });
    }

    /// `acpmux restore ID` (`_acpmux/lifecycle {restore}`): back in the lists (unarchived, and
    /// undeleted when deleted), and its log back on this disk, fetched from cloud history when it
    /// went there. What changed: `{sessionId, unarchived, rehydrated}`.
    pub(crate) async fn lifecycle_restore(
        self: &Arc<Self>,
        session: Arc<Session>,
    ) -> Result<Value, RpcError> {
        let deleted =
            session.read_meta(|m| m.tags.contains_key(super::history_delete::DELETED_TAG));
        if deleted {
            self.history_restore(&session).map_err(|e| RpcError::internal(e.to_string()))?;
        }
        // The log comes back before the unarchive: that writes a record, and an append to a cold
        // log brings it back itself, its `cold` mark cleared later by the cold worker; a
        // rehydrate after it found the log warm and, once the worker had run, reported nothing
        // brought back.
        let hub = self.clone();
        let chat = session.clone();
        let rehydrated = tokio::task::spawn_blocking(move || hub.rehydrate_chat(&chat))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
            .map_err(|e| RpcError::internal(format!("{e:#}")))?;
        let unarchived = self.set_archived(&session, false, false)? || deleted;
        Ok(json!({"sessionId": session.id, "unarchived": unarchived, "rehydrated": rehydrated}))
    }
}

fn append_line(path: &std::path::Path, taken: &Taken) -> anyhow::Result<()> {
    use std::io::Write as _;
    let mut bytes = serde_json::to_vec(taken)?;
    bytes.push(b'\n');
    #[cfg(unix)]
    let mut file = crate::config::private_state_append(path)?;
    #[cfg(windows)]
    let mut file = {
        crate::config::refuse_lost_home(path)?;
        crate::owner_only::open_append(path)?
    };
    file.write_all(&bytes)?;
    Ok(())
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "session_lifecycle_tests.rs"]
mod tests;

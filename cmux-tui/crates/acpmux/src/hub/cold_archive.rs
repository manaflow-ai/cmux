//! Part of `Hub`; see `hub/mod.rs`. Cold archive of old agent chats.
//!
//! Leo, 2026-11-09: "why is it even so big anyways? just bc of claude? is there a way for
//! us to compress super hard? potentially auto compress old history to save disk? some sort of
//! cold archival thing, like a TRUE \"archive chat\" type thing that you can stil preview a sliver
//! of but otherwise just... like, essentially put the same kinda scrutiny we do on RAM as we do for
//! disk usage"
//!
//! A chat with no agent and nothing under way can have its log moved into one zstd file
//! (`store/cold.rs`). Before that, its preview is read from the log: its message count and last
//! [`PREVIEW_MESSAGES`] messages, each cut to [`PREVIEW_CHARS`] (masked before the cut,
//! `preview_text`; a peer reads every one masked, `server/peer_text.rs`). The preview and the
//! bytes before and after go in `session.json` (`SessionMeta::cold`), and the chat's summary
//! carries them as `coldArchive`, so the list shows an archived chat as before, from
//! `session.json` alone: listing and startup cost the same however many chats are archived or how
//! big they were. The daemon's
//! startup reads no archived chat's log (`load_logs`); there is nothing in it to restore (an
//! archived chat had no turn, queue or agent).
//!
//! The log comes back on its own: opening the chat (`session_log_at`), a replay
//! (`scan_events`, `events`) or any other read of the log rehydrates it, byte for byte, and the
//! preview is dropped. Any rehydrate, on any path (a search's read through the store too), calls
//! the store's hook (`watch_rehydrates`), and `rehydrate_worker` drops that chat's preview from
//! `session.json` right after; one a crash left behind goes at the next start (`cold_at_start`).
//! Each change of a chat's archive goes to the watchers as a `session_changed` (`cold_changed`):
//! no record is logged for it, since a write to the log brings the archive back.
//!
//! `_acpmux/cold_archive {sessionId, archived}` archives one chat now (`archived: true`) or brings
//! it back (`false`). With `agents.chats.coldArchive` on (on by default), the retention worker
//! (`hub/retention.rs`, same wakes and stop condition) also archives every chat idle for
//! `agents.chats.coldArchiveAfterDays` (default 7; a closed chat: `coldArchiveClosedAfterDays`, default 1): no record logged and no metadata change in
//! that long. The settings are read from the settings file at each pass.
//!
//! A chat brought back is not archived again by an automatic pass (this one or the store
//! pressure pass, `store_pressure.rs`) for [`REARCHIVE_HOLD_MS`] after ([`Recent`]). A read
//! leaves `updated_at` as it was, so the 30-day pass took the same chat again at its next
//! wake, and the next read brought it back: on a lane VM, 2026-11-26 20:10Z to
//! 2026-11-27 01:34Z, 2,249 rehydrates of 453 chats (one 14 times), 11.0 GB decompressed, and
//! passes archiving 391, 305 and 289 chats each, beside the 1 h when the daemon grew 752 MB.
//! `_acpmux/cold_archive` still archives a chat when asked. `daemon status` shows the churn
//! as `gauges.coldRehydrates`.

use super::*;
use crate::store::{ColdPreview, PreviewMessage};

/// The `dir` and `kind` of the unlogged hub event that says a chat's archive came or went
/// (`cold_changed`); `server::deliver` sends it as a `session_changed`. Its `dir` also routes
/// any other unlogged row change (`row_notice`), whose `kind` names it.
pub(crate) const COLD_CHANGED: &str = "cold_archive";

/// An unlogged event of `session`'s row: `dir` routes it (`server::deliver`), `kind` names it.
fn unlogged_row_event(session: &Session, kind: &str) -> HubEvent {
    HubEvent {
        session_id: session.id.clone(),
        record: Arc::new(EventRecord {
            seq: 0,
            at: now_ms(),
            dir: COLD_CHANGED.into(),
            kind: kind.into(),
            msg: json!({}),
            host_seq: None,
        }),
        remote: None,
        update_line: Default::default(),
        event_params: Default::default(),
        row: Default::default(),
        list_seq: 0,
        peer_batch: false,
    }
}

/// The messages a preview keeps.
const PREVIEW_MESSAGES: usize = 3;
/// The characters a preview keeps of each.
const PREVIEW_CHARS: usize = 280;
/// How much of a longer message is scanned for secrets before its cut: past the cut, so a secret
/// that starts before it is still whole when it is masked.
const PREVIEW_SCAN_CHARS: usize = PREVIEW_CHARS + 4096;
/// Whether idle chats are archived on their own.
pub(crate) const SETTING_ON: &str = "agents.chats.coldArchive";
/// After how many idle days.
pub(crate) const SETTING_DAYS: &str = "agents.chats.coldArchiveAfterDays";
const DEFAULT_DAYS: u64 = 7;
/// After how many idle days a *closed* chat is archived (shorter: nobody waits on it).
pub(crate) const SETTING_CLOSED_DAYS: &str = "agents.chats.coldArchiveClosedAfterDays";
const DEFAULT_CLOSED_DAYS: u64 = 1;

/// How long a chat brought back from its archive stays out of the automatic passes.
pub(crate) const REARCHIVE_HOLD_MS: u64 = 6 * 60 * 60 * 1000;

/// Whether a log whose newest segment was written at `written_at` came back lately while the
/// chat itself stayed as it was (`updated_at` older): a rehydrate writes every segment anew
/// (`store/cold.rs` `thaw`), and so does a compaction; a new record moves `updated_at` too.
/// The hold [`Recent`] keeps, read from the disk, so it outlives the daemon.
pub(crate) fn log_back_lately(written_at: Option<u64>, updated_at: u64, now: u64) -> bool {
    written_at.is_some_and(|written| {
        updated_at < written && now.saturating_sub(written) < REARCHIVE_HOLD_MS
    })
}

/// The most chats [`Recent`] remembers; past it the oldest go first (counted as `evicted`).
pub(crate) const RECENT_CAP: usize = 4096;

/// The chats brought back from their cold archive lately (`Hub::cold_recent`), each with when:
/// at most [`RECENT_CAP`], none older than [`REARCHIVE_HOLD_MS`] once a newer one comes.
#[derive(Default)]
pub(crate) struct Recent {
    at: std::collections::HashMap<String, u64>,
    /// `(when, id)` in the order they came; an entry whose `when` is no longer the chat's own
    /// in `at` was replaced by a later rehydrate and is skipped.
    order: std::collections::VecDeque<(u64, String)>,
}

impl Recent {
    /// Notes `id` brought back at `now`, and lets go what is past the hold or over the cap:
    /// how many it let go while still inside the hold.
    pub(crate) fn note(&mut self, id: &str, now: u64) -> u64 {
        self.at.insert(id.to_owned(), now);
        self.order.push_back((now, id.to_owned()));
        let mut evicted = 0;
        while let Some((when, front)) = self.order.front() {
            let current = self.at.get(front) == Some(when);
            let old = now.saturating_sub(*when) >= REARCHIVE_HOLD_MS;
            if current && !old && self.at.len() <= RECENT_CAP {
                break;
            }
            if current {
                self.at.remove(front);
                evicted += u64::from(!old);
            }
            self.order.pop_front();
        }
        // One chat brought back again and again leaves replaced entries mid-queue: rebuild
        // the queue from the map before it holds more than twice the cap.
        if self.order.len() > 2 * RECENT_CAP {
            let mut order: Vec<(u64, String)> =
                self.at.iter().map(|(id, when)| (*when, id.clone())).collect();
            order.sort();
            self.order = order.into();
        }
        evicted
    }

    /// Whether `id` came back less than [`REARCHIVE_HOLD_MS`] before `now`.
    pub(crate) fn lately(&self, id: &str, now: u64) -> bool {
        self.at.get(id).is_some_and(|when| now.saturating_sub(*when) < REARCHIVE_HOLD_MS)
    }

    pub(crate) fn len(&self) -> usize {
        self.at.len()
    }
}

/// How long a chat stays idle before a pass archives it, from the settings document; None when
/// automatic archiving is off.
pub(crate) fn auto_after(doc: &Value) -> Option<std::time::Duration> {
    // On unless set false: a closed or idle chat compresses on its own (Leo: "we need to have
    // these more automated without you even doing anything").
    if crate::user_settings::value(doc, SETTING_ON) == Some(Value::Bool(false)) {
        return None;
    }
    let days = crate::user_settings::value(doc, SETTING_DAYS)
        .and_then(|v| v.as_u64())
        .filter(|days| *days > 0)
        .unwrap_or(DEFAULT_DAYS);
    Some(std::time::Duration::from_secs(days.saturating_mul(86_400)))
}

/// How long a *closed* chat stays idle before a pass archives it: [`DEFAULT_CLOSED_DAYS`], never
/// longer than [`auto_after`]; None when automatic archiving is off.
pub(crate) fn auto_closed_after(doc: &Value) -> Option<std::time::Duration> {
    let idle = auto_after(doc)?;
    let days = crate::user_settings::value(doc, SETTING_CLOSED_DAYS)
        .and_then(|v| v.as_u64())
        .filter(|days| *days > 0)
        .unwrap_or(DEFAULT_CLOSED_DAYS);
    Some(std::time::Duration::from_secs(days.saturating_mul(86_400)).min(idle))
}

/// [`auto_after`] and [`auto_closed_after`] of the settings file as it is now.
fn auto_after_now() -> Option<(std::time::Duration, std::time::Duration)> {
    let doc = crate::user_settings::read().into_document_or_default()?;
    Some((auto_after(&doc)?, auto_closed_after(&doc)?))
}

/// A preview's messages: each of `entries` (the log's last ones) cut to [`PREVIEW_CHARS`].
fn preview_messages(
    entries: impl IntoIterator<Item = crate::session_search::Entry>,
) -> Vec<PreviewMessage> {
    entries
        .into_iter()
        .map(|entry| {
            let role = serde_json::to_value(entry.role)
                .ok()
                .and_then(|v| v.as_str().map(str::to_owned))
                .unwrap_or_default();
            PreviewMessage { role, text: preview_text(&entry.text), at: entry.at }
        })
        .collect()
}

/// One message of a preview: whole when it fits, else its first [`PREVIEW_CHARS`], masked before
/// the cut (`secret_scan`) as a list row's long title is (`hub/views.rs`, `summary_title`): a
/// secret the cut would split is masked whole, never left as a head a peer's masking no longer
/// knows (third review of #39141, F1). A whole message keeps its raw text, which a peer reads
/// masked (`server/peer_text.rs`).
fn preview_text(text: &str) -> String {
    if text.chars().nth(PREVIEW_CHARS).is_none() {
        return text.to_owned();
    }
    let head: String = text.chars().take(PREVIEW_SCAN_CHARS).collect();
    let mut cut: String = crate::secret_scan::mask(&head).chars().take(PREVIEW_CHARS).collect();
    cut.push('…');
    cut
}

impl Hub {
    /// `_acpmux/cold_archive`: archive `session` now, or bring its log back.
    pub async fn cold_archive_request(
        self: &Arc<Self>,
        session: Arc<Session>,
        archived: bool,
    ) -> Result<Value, RpcError> {
        let hub = self.clone();
        let s = session.clone();
        let done = tokio::task::spawn_blocking(move || {
            if archived {
                let hosted = Self::live_host_sessions();
                hub.cold_archive_chat(&s, None, &hosted).map(|_| ()).map_err(|why| {
                    RpcError::new(-32000, format!("the chat is not archived: {why}"))
                })
            } else {
                hub.rehydrate_chat(&s).map(|_| ()).map_err(|e| RpcError::internal(format!("{e:#}")))
            }
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
        done?;
        Ok(self.session_summary(&session))
    }

    /// Archives `session`'s log, when nothing may use it now and, with `cutoff` (ms), it was idle
    /// since then. Its preview, or why not.
    pub(crate) fn cold_archive_chat(
        &self,
        session: &Arc<Session>,
        cutoff: Option<u64>,
        hosted: &std::collections::HashSet<String>,
    ) -> Result<ColdPreview, &'static str> {
        let seen = self.coldable(session, cutoff, hosted)?;
        // The whole log is read once for its messages; only the last few are held.
        let mut count = 0u64;
        let mut entries = std::collections::VecDeque::with_capacity(PREVIEW_MESSAGES + 1);
        let read = self.store.text_entries(&session.id, &mut |entry| {
            count += 1;
            entries.push_back(entry);
            if entries.len() > PREVIEW_MESSAGES {
                entries.pop_front();
            }
        });
        if let Err(e) = read {
            tracing::warn!(session = %session.id, "cold archive: preview: {e:#}");
            return Err("error");
        }
        let (messages, last) = (count, preview_messages(entries));
        let staged = match self.store.stage_cold(&session.id) {
            Ok(Some(staged)) => staged,
            Ok(None) => return Err("no log"),
            Err(e) => {
                tracing::warn!(session = %session.id, "cold archive: {e:#}");
                return Err("error");
            }
        };
        let stats = staged.stats;
        let committed = {
            let _order = session.append_lock.lock().unwrap_or_else(|e| e.into_inner());
            if self.still_coldable(session, seen) {
                self.store.commit_cold(&session.id, staged)
            } else {
                Ok(false)
            }
        };
        match committed {
            Ok(true) => {}
            Ok(false) => return Err("changed"),
            Err(e) => {
                tracing::warn!(session = %session.id, "cold archive: {e:#}");
                return Err("error");
            }
        }
        // The pack (`history-pack`, `pack_as_it_grows.rs`) is a second, regenerable copy of the
        // log a move reads: an archived chat keeps one copy, the archive. A move packs it again.
        self.drop_pack_store(&session.id);
        #[cfg(test)]
        after_cold_commit(self, session);
        let preview = ColdPreview {
            archived_at: now_ms(),
            messages,
            bytes_before: stats.bytes_before,
            bytes_after: stats.bytes_after,
            last,
        };
        session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold = Some(preview.clone());
        // A read may have brought the log back since the commit, and the worker found no preview
        // to drop then (second review of #39141: the chat stayed marked archived with its log
        // back). The preview is in before this look: a rehydrate that removes the archive after
        // it wakes the worker after it too, which drops the preview then.
        if !self.store.is_cold(&session.id) {
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold = None;
            self.cold_changed(session);
            return Err("changed");
        }
        // A failed save leaves the chat archived without its preview: it lists as before, and its
        // first read brings it back.
        self.save_meta(session);
        self.cold_changed(session);
        tracing::info!(
            session = %session.id,
            before = stats.bytes_before,
            after = stats.bytes_after,
            "cold-archived a chat"
        );
        Ok(preview)
    }

    /// Brings `session`'s log back from its cold archive and drops its preview. Whether it was
    /// archived.
    pub(crate) fn rehydrate_chat(&self, session: &Session) -> anyhow::Result<bool> {
        // The store hook can wake the rehydrate worker before `rehydrate` returns. Capture the
        // row's archived state before entering the store so the RPC still reports what it began.
        let had = session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold.is_some();
        let back = self.store.rehydrate(&session.id)?;
        let cleared = session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold.take().is_some();
        if cleared {
            self.save_meta(session);
        }
        if back || had || cleared {
            self.cold_changed(session);
        }
        Ok(back || had || cleared)
    }

    /// Tells the watchers `session`'s row changed: its `coldArchive` came or went. Not a logged
    /// record (an append would bring the archive back), so it has no seq.
    pub(super) fn cold_changed(&self, session: &Session) {
        let _ = self.events.send(unlogged_row_event(session, COLD_CHANGED));
    }

    /// Tells the watchers `session`'s own row changed with no logged record (`kind` says what,
    /// e.g. its time breakdown was seeded): only its cached row goes stale.
    pub(super) fn row_notice(&self, session: &Session, kind: &str) {
        let _ = self.events.send_row(session, unlogged_row_event(session, kind));
    }

    /// Installs the store's rehydrate hook: the chat's id goes in `cold_rehydrated` and in
    /// `cold_recent`, and the worker wakes. The hook runs inside the store's locks (an append's,
    /// a read's), so it takes only those two leaf locks, which nothing else holds across a call.
    pub(super) fn watch_rehydrates(&self) {
        let (set, wake) = (self.cold_rehydrated.clone(), self.cold_wake.clone());
        let recent = self.cold_recent.clone();
        self.store.on_rehydrate(Arc::new(move |id: &str| {
            set.lock().unwrap_or_else(|e| e.into_inner()).insert(id.to_owned());
            {
                let mut recent = recent.lock().unwrap_or_else(|e| e.into_inner());
                let evicted = recent.note(id, now_ms());
                crate::gauges::cold_rehydrates().rehydrated(recent.len(), RECENT_CAP, evicted);
            }
            wake.notify_one();
        }));
    }

    /// Whether an automatic pass leaves `session` alone: it came back from its archive less
    /// than [`REARCHIVE_HOLD_MS`] ago (counted as `heldBack`).
    pub(super) fn rehydrated_lately(&self, session: &Session) -> bool {
        let lately = self
            .cold_recent
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .lately(&session.id, now_ms());
        if lately {
            crate::gauges::cold_rehydrates().held_back(1);
        }
        lately
    }

    /// Drops the preview of every chat the store brought back since the last call, in memory and
    /// in `session.json`. How many it dropped.
    pub(crate) fn settle_rehydrated(&self) -> usize {
        let ids =
            std::mem::take(&mut *self.cold_rehydrated.lock().unwrap_or_else(|e| e.into_inner()));
        let mut dropped = 0;
        for id in ids {
            let live = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(&id).cloned();
            let Some(session) = live else { continue };
            // A chat with a preview is never archived again until the preview goes
            // (`coldable`), so one still cold here was not brought back after all.
            if self.store.is_cold(&id) {
                continue;
            }
            let had = session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold.take().is_some();
            if had {
                self.save_meta(&session);
                self.cold_changed(&session);
                dropped += 1;
            }
        }
        dropped
    }

    /// The worker that drops a rehydrated chat's preview (`settle_rehydrated`), one per daemon:
    /// it waits on the hook's wake, holds the hub weakly, and ends when the daemon shuts down (its
    /// stop condition: the shutdown wakes it, `shutdown_sessions`) or the hub is gone.
    pub(super) fn rehydrate_worker(self: &Arc<Self>) {
        let hub = Arc::downgrade(self);
        let wake = self.cold_wake.clone();
        self.scope.spawn_until_cancelled("rehydrate-worker", async move {
            loop {
                wake.notified().await;
                let Some(hub) = hub.upgrade() else { return };
                if hub.shutting_down() {
                    return;
                }
                let h = hub.clone();
                drop(hub);
                if let Err(e) = tokio::task::spawn_blocking(move || h.settle_rehydrated()).await {
                    tracing::warn!("cold archive: drop rehydrated previews: {e}");
                }
            }
        });
    }

    /// At the daemon's start (`load_logs`): whether `session` is archived, one look at the disk
    /// for a chat with a preview and none for any other. A preview whose log is back is dropped.
    pub(super) fn cold_at_start(&self, session: &Session) -> bool {
        if session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold.is_none() {
            return false;
        }
        if self.store.is_cold(&session.id) {
            return true;
        }
        session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold = None;
        self.save_meta(session);
        false
    }

    /// [`Self::rehydrate_chat`] for a chat about to be read, when its metadata says it is
    /// archived; a failure is logged, and the read that follows fails on its own.
    pub(super) fn warm_chat(&self, session: &Session) {
        if session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold.is_none() {
            return;
        }
        if let Err(e) = self.rehydrate_chat(session) {
            tracing::warn!(session = %session.id, "rehydrate a cold-archived chat: {e:#}");
        }
    }

    /// [`Self::warm_chat`] by id, for a chat the hub holds.
    pub(super) fn warm_chat_id(&self, id: &str) {
        let live = self.session_get(id);
        if let Some(session) = live {
            self.warm_chat(&session);
        }
    }

    /// Whether `session` may be archived now: its `updated_at`, or why not. As a retention pass's
    /// `retainable`, but an idle chat counts as well as a closed one.
    fn coldable(
        &self,
        session: &Session,
        cutoff: Option<u64>,
        hosted: &std::collections::HashSet<String>,
    ) -> Result<u64, &'static str> {
        let meta = session.meta();
        if meta.cold.is_some() || self.store.is_cold(&session.id) {
            return Err("archived");
        }
        if !matches!(meta.status, SessionStatus::Closed | SessionStatus::Idle) {
            return Err("open");
        }
        if cutoff.is_some_and(|cutoff| self.age(session, &meta) > cutoff) {
            return Err("recent");
        }
        let no_agent = session.child.try_lock().is_ok_and(|child| child.is_none());
        if !no_agent || hosted.contains(&session.id) {
            return Err("agent");
        }
        if session.attached.load(Ordering::SeqCst) > 0 {
            return Err("attached");
        }
        if !self.session_log_loaded(session) {
            return Err("unread");
        }
        let importing =
            self.importing.lock().unwrap_or_else(|e| e.into_inner()).contains(&session.id);
        if session.purged.load(Ordering::SeqCst)
            || session.replaced.load(Ordering::SeqCst)
            || session.loading.load(Ordering::SeqCst)
            || session.turn().is_some()
            || session.queued() > 0
            || meta.watching.is_some()
            || session.moving().is_some()
            || importing
            || self.has_auto_resume_mark(session)
        {
            return Err("busy");
        }
        Ok(meta.updated_at)
    }

    /// Under the chat's append lock, right before the archive goes in: nothing changed since
    /// `coldable` let it in (as retention's `untouched`).
    fn still_coldable(&self, session: &Session, seen: u64) -> bool {
        let meta = session.meta();
        matches!(meta.status, SessionStatus::Closed | SessionStatus::Idle)
            && meta.updated_at == seen
            && session.status_writes.load(Ordering::SeqCst) == 0
            && session.child.try_lock().is_ok_and(|child| child.is_none())
            && session.attached.load(Ordering::SeqCst) == 0
            && session.turn().is_none()
            && session.queued() == 0
            && !self.has_auto_resume_mark(session)
            && !session.purged.load(Ordering::SeqCst)
            && !session.replaced.load(Ordering::SeqCst)
            && !session.loading.load(Ordering::SeqCst)
            && session.moving().is_none()
            && !self.importing.lock().unwrap_or_else(|e| e.into_inner()).contains(&session.id)
    }

    /// The automatic pass, on the retention worker (`hub/retention.rs`): every chat idle past
    /// the setting, oldest first, one at a time, stopping between two chats at a shutdown. A
    /// preview whose chat a store read brought back is dropped here. Nothing when the setting is
    /// off.
    pub(super) fn cold_pass(self: &Arc<Self>) {
        if let Some((idle, closed)) = auto_after_now() {
            self.cold_pass_after_split(idle, closed);
        }
    }

    /// [`Self::cold_pass`] for chats idle longer than `after`: how many it archived.
    fn cold_pass_after(self: &Arc<Self>, after: std::time::Duration) -> u64 {
        self.cold_pass_after_split(after, after)
    }

    /// [`Self::cold_pass`]: chats idle longer than `idle`, and closed ones longer than `closed`.
    fn cold_pass_after_split(
        self: &Arc<Self>,
        idle: std::time::Duration,
        closed: std::time::Duration,
    ) -> u64 {
        let cutoff_of = |after: std::time::Duration| {
            now_ms().saturating_sub(u64::try_from(after.as_millis()).unwrap_or(u64::MAX))
        };
        let (idle_cutoff, closed_cutoff) = (cutoff_of(idle), cutoff_of(closed));
        let hosted = Self::live_host_sessions();
        let rehydrated = self.rehydrate_evicted_for_maintenance();
        let mut sessions = self.sessions();
        sessions.sort_by_key(|s| s.read_meta(|m| m.updated_at));
        let (mut archived, mut before, mut after_bytes) = (0u64, 0u64, 0u64);
        for session in &sessions {
            if self.shutting_down() {
                break;
            }
            if session.read_meta(|m| m.cold.clone()).is_some() {
                if !self.store.is_cold(&session.id) {
                    self.warm_chat(&session);
                }
                continue;
            }
            if self.rehydrated_lately(&session) {
                continue;
            }
            if rehydrated.contains(&session.id) && !self.session_log_loaded(&session) {
                self.load_session_log(&session);
            }
            let cutoff = if matches!(session.meta().status, SessionStatus::Closed) {
                closed_cutoff
            } else {
                idle_cutoff
            };
            // `Recent` is in memory: a restart forgot every chat a read brought back, and this
            // pass (on the retention worker, minutes after the start) archived them all again.
            // A developer Mac, 2026-12-08..10: 45 daemon starts, about 17k rehydrates and 17k
            // archives, 70% of them in the 10 minutes after a start, one 34 MB chat archived 7
            // times byte for byte the same; the daemon sat at 100-110% CPU in `stage_cold`
            // (zstd and sha256) after each start. The log's own write time holds it across one.
            let updated_at = session.read_meta(|m| m.updated_at);
            if log_back_lately(self.store.log_written_at(&session.id), updated_at, now_ms()) {
                crate::gauges::cold_rehydrates().held_back(1);
                continue;
            }
            if let Ok(preview) = self.cold_archive_chat(&session, Some(cutoff), &hosted) {
                archived += 1;
                before += preview.bytes_before;
                after_bytes += preview.bytes_after;
            }
        }
        drop(sessions);
        self.evict_maintenance_rehydrates(&rehydrated);
        if archived > 0 {
            tracing::info!("cold archive: {archived} idle chats, {before} bytes to {after_bytes}");
        }
        archived
    }
}

#[cfg(test)]
thread_local! {
    /// Test seam (second review of #39141): runs right after an archive's commit, before its
    /// preview goes in.
    pub(super) static AFTER_COLD_COMMIT: std::cell::Cell<Option<fn(&Hub, &Session)>> =
        const { std::cell::Cell::new(None) };
}

/// Runs the `AFTER_COLD_COMMIT` seam, once.
#[cfg(test)]
fn after_cold_commit(hub: &Hub, session: &Session) {
    if let Some(f) = AFTER_COLD_COMMIT.take() {
        f(hub, session);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "cold_archive_tests.rs"]
mod tests;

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
//! it back (`false`). With `agents.chats.coldArchive` on (off by default), the retention worker
//! (`hub/retention.rs`, same wakes and stop condition) also archives every chat idle for
//! `agents.chats.coldArchiveAfterDays` (default 30): no record logged and no metadata change in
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
use cmux_tui_util::sort::SliceSortErased as _;

/// The `dir` and `kind` of the unlogged hub event that says a chat's archive came or went
/// (`cold_changed`); `server::deliver` sends it as a `session_changed`. Its `dir` also routes
/// any other unlogged row change (`row_notice`), whose `kind` names it.
pub(crate) const COLD_CHANGED: &str = "cold_archive";

/// An unlogged event of `session`'s row: `dir` routes it (`server::deliver`), `kind` names it.
fn unlogged_row_event(session: &Session, kind: &str) -> HubEvent {
    HubEvent {
        session_id: session.id_shared.clone(),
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
const DEFAULT_DAYS: u64 = 30;

/// How long a chat brought back from its archive stays out of the automatic passes.
pub(crate) const REARCHIVE_HOLD_MS: u64 = 6 * 60 * 60 * 1000;
/// Grace period after daemon startup before the automatic cold-archive pass begins, so agent
/// adoption, warm-pool starts, and interactive work after launch/takeover are not starved.
pub(super) const STARTUP_DELAY: std::time::Duration = std::time::Duration::from_secs(120);
/// Maximum idle chats archived in a single automatic pass; any remaining backlog continues after
/// [`CONTINUATION_DELAY`].
pub(super) const PASS_MAX_CHATS: u64 = 16;
/// Maximum uncompressed log bytes archived in a single automatic pass (always allowing the first
/// eligible chat so a single large chat still makes progress).
pub(super) const PASS_MAX_BYTES: u64 = 128 * 1024 * 1024;
/// Pause between chats inside an automatic pass when the host is quiet.
pub(super) const INTER_CHAT_PAUSE: std::time::Duration = std::time::Duration::from_millis(250);
/// Longer pause between chats when an interactive turn is active or host load exceeds core count.
pub(super) const BUSY_INTER_CHAT_PAUSE: std::time::Duration = std::time::Duration::from_secs(2);
/// Delay before resuming an automatic cold-archive pass that hit its per-pass cap.
pub(super) const CONTINUATION_DELAY: std::time::Duration = std::time::Duration::from_secs(60);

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
    /// Cold archives (`session_id -> archived_at`) that hit the 64 MiB single-blob cap after
    /// sealing, so later passes skip them until they are rehydrated and archived anew.
    oversize: std::collections::HashMap<String, u64>,
}

impl Recent {
    /// Notes `id` brought back at `now`, and lets go what is past the hold or over the cap:
    /// how many it let go while still inside the hold.
    pub(crate) fn note(&mut self, id: &str, now: u64) -> u64 {
        self.oversize.remove(id);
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

    /// Remembers that `id`'s current cold archive (`archived_at`) sealed over the 64 MiB cap.
    pub(crate) fn note_oversize(&mut self, id: &str, archived_at: u64) {
        if self.oversize.len() >= RECENT_CAP
            && !self.oversize.contains_key(id)
            && let Some(oldest) =
                self.oversize.iter().min_by_key(|(_, at)| **at).map(|(k, _)| k.clone())
        {
            self.oversize.remove(&oldest);
        }
        self.oversize.insert(id.to_owned(), archived_at);
    }

    /// Whether `id`'s current cold archive (`archived_at`) already hit the 64 MiB cap.
    pub(crate) fn is_oversize(&self, id: &str, archived_at: u64) -> bool {
        self.oversize.get(id) == Some(&archived_at)
    }
}

/// How long a chat stays idle before a pass archives it, from the settings document; None when
/// automatic archiving is off.
pub(crate) fn auto_after(doc: &Value) -> Option<std::time::Duration> {
    if crate::user_settings::value(doc, SETTING_ON) != Some(Value::Bool(true)) {
        return None;
    }
    let days = crate::user_settings::value(doc, SETTING_DAYS)
        .and_then(|v| v.as_u64())
        .filter(|days| *days > 0)
        .unwrap_or(DEFAULT_DAYS);
    Some(std::time::Duration::from_secs(days.saturating_mul(86_400)))
}

/// [`auto_after`] of the settings file as it is now.
fn auto_after_now() -> Option<std::time::Duration> {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => auto_after(&doc),
        _ => None,
    }
}

/// Fast conservative byte filter for `Store::scan_matching` when building a cold-archive preview:
/// skips non-message records before JSON parsing and avoids writing throwaway `search-index/`
/// files that `commit_cold` would immediately delete.
fn preview_line_may_match(line: &[u8]) -> bool {
    if let Some(pos) = memchr::memmem::find(line, b"\"kind\":\"")
        && let Some(rest) = line.get(pos + 8..)
        && let Some(end) = memchr::memchr(b'"', rest)
        && let Some(kind) = rest.get(..end)
    {
        return crate::session_search::KINDS.iter().any(|k| k.as_bytes() == kind);
    }
    crate::session_search::KINDS
        .iter()
        .any(|kind| memchr::memmem::find(line, kind.as_bytes()).is_some())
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
        self.cold_archive_chat_at(session, cutoff, hosted, false)
    }

    /// [`Self::cold_archive_chat`], with `background` lowering the lock-free preview scan and zstd
    /// staging to [`crate::qos::background`] while keeping the locked commit at normal priority.
    pub(super) fn cold_archive_chat_at(
        &self,
        session: &Arc<Session>,
        cutoff: Option<u64>,
        hosted: &std::collections::HashSet<String>,
        background: bool,
    ) -> Result<ColdPreview, &'static str> {
        let seen = self.coldable(session, cutoff, hosted)?;
        // Stream the log once for its preview without writing throwaway `search-index/` files or
        // buffering every entry in memory, then stage the zstd archive; neither holds any lock
        // chat traffic takes, so automatic passes run them in background QoS.
        let stage =
            || -> Result<(u64, Vec<PreviewMessage>, crate::store::StagedCold), &'static str> {
                let mut count = 0u64;
                let mut entries = std::collections::VecDeque::with_capacity(PREVIEW_MESSAGES + 1);
                let read = crate::session_search::project_records(
                    |feed| {
                        self.store.scan_matching(
                            &session.id,
                            0,
                            &preview_line_may_match,
                            &mut |rec| {
                                feed(rec);
                                true
                            },
                        )
                    },
                    &mut |entry| {
                        count += 1;
                        entries.push_back(entry);
                        if entries.len() > PREVIEW_MESSAGES {
                            entries.pop_front();
                        }
                    },
                );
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
                Ok((messages, last, staged))
            };
        let (messages, last, staged) =
            if background { crate::qos::background(stage) } else { stage() }?;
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
        // Release per-session log caches now that the chat's log is cold on disk.
        self.forget_cold_session_caches(session);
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

    /// Drops in-memory log-derived caches on `session` after its log moved into `cold.zst`:
    /// each reloads lazily if the chat is ever reopened and rehydrated.
    fn forget_cold_session_caches(&self, session: &Session) {
        self.forget_history_fold(session);
        *session.reply_slot.lock().unwrap_or_else(|e| e.into_inner()) = Default::default();
        *session.message_ids.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *session.prompt_index.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    /// Brings `session`'s log back from its cold archive and drops its preview. Whether it was
    /// archived.
    pub(crate) fn rehydrate_chat(&self, session: &Session) -> anyhow::Result<bool> {
        let back = self.store.rehydrate(&session.id)?;
        let had = session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold.take().is_some();
        if had {
            self.save_meta(session);
        }
        if back || had {
            self.cold_changed(session);
        }
        Ok(back || had)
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

    /// Whether an automatic pass holds `session` back after a rehydrate, either from `cold_recent`
    /// in memory or from its log's write time on disk across a daemon restart.
    pub(super) fn cold_held_after_rehydrate(&self, session: &Session, now: u64) -> bool {
        if self.rehydrated_lately(session) {
            return true;
        }
        let updated_at = session.read_meta(|m| m.updated_at);
        if log_back_lately(self.store.log_written_at(&session.id), updated_at, now) {
            crate::gauges::cold_rehydrates().held_back(1);
            return true;
        }
        false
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

    /// Whether `session` is currently cold-archived in metadata or on disk.
    pub(crate) fn session_is_cold(&self, session: &Session) -> bool {
        session.read_meta(|m| m.cold.is_some()) || self.store.is_cold(&session.id)
    }

    /// Wait until `session`'s log is read, skipping cold-archived chats (their log holds no
    /// turn, queue or agent to restore) so metadata, auth and empty-queue checks never
    /// decompress a cold archive to disk.
    pub(crate) async fn session_log_if_warm(self: &Arc<Self>, session: &Arc<Session>) {
        if session.read_meta(|m| m.cold.is_some()) {
            return;
        }
        self.session_log(session).await;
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

    /// Whether interactive turns are active or the machine's 1-minute load average exceeds its
    /// logical core count: used to pace background cold-archiving more gently while the host is
    /// busy.
    fn cold_pass_host_busy(&self) -> bool {
        let active_turn = self
            .live_session_handles()
            .iter()
            .any(|s| s.turn().is_some() || s.turn_claimed.load(Ordering::SeqCst));
        if active_turn {
            return true;
        }
        #[cfg(unix)]
        {
            let mut load = [0.0_f64; 1];
            let cores =
                std::thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get) as f64;
            // SAFETY: `getloadavg` writes at most 1 `c_double` into `load`.
            if unsafe { libc::getloadavg(load.as_mut_ptr(), 1) } == 1 && load[0] >= cores {
                return true;
            }
        }
        false
    }

    /// Whether `session` should be skipped before archiving in an automatic pass, settling stale
    /// cold metadata and counting recently-rehydrated hold-backs.
    fn cold_pass_skip(
        &self,
        session: &Arc<Session>,
        cutoff: u64,
        hosted: &std::collections::HashSet<String>,
    ) -> bool {
        if session.read_meta(|m| m.cold.clone()).is_some() {
            if !self.store.is_cold(&session.id) {
                self.warm_chat(session);
            }
            return true;
        }
        if self.cold_held_after_rehydrate(session, now_ms()) {
            return true;
        }
        self.coldable(session, Some(cutoff), hosted).is_err()
    }

    /// The automatic pass, on the retention worker (`hub/retention.rs`): archives at most
    /// [`PASS_MAX_CHATS`] chats and [`PASS_MAX_BYTES`] uncompressed bytes per pass, oldest first,
    /// one chat per blocking turn at background QoS with a yield pause between chats. Returns
    /// whether more eligible chats remain so the worker can resume after [`CONTINUATION_DELAY`].
    pub(super) async fn cold_pass_async(self: &Arc<Self>) -> bool {
        let Some(after) = auto_after_now() else { return false };
        self.cold_pass_async_with(
            after,
            PASS_MAX_CHATS,
            PASS_MAX_BYTES,
            INTER_CHAT_PAUSE,
            BUSY_INTER_CHAT_PAUSE,
        )
        .await
        .1
    }

    async fn cold_pass_async_with(
        self: &Arc<Self>,
        after: std::time::Duration,
        max_chats: u64,
        max_bytes: u64,
        pause: std::time::Duration,
        busy_pause: std::time::Duration,
    ) -> (u64, bool) {
        let cutoff = now_ms().saturating_sub(u64::try_from(after.as_millis()).unwrap_or(u64::MAX));
        let hub = self.clone();
        let Ok((hosted, sessions)) = tokio::task::spawn_blocking(move || {
            let hosted = Arc::new(Self::live_host_sessions());
            let mut sessions = hub.sessions();
            sessions.sort_by_key_erased(|s| s.read_meta(|m| m.updated_at));
            (hosted, sessions)
        })
        .await
        else {
            return (0, false);
        };
        let (mut archived, mut before, mut after_bytes, mut has_more) = (0u64, 0u64, 0u64, false);
        for session in sessions {
            if self.shutting_down() {
                break;
            }
            let at_budget = archived >= max_chats || (archived > 0 && before >= max_bytes);
            let hub = self.clone();
            let s = session.clone();
            let hosted_ref = hosted.clone();
            let step = tokio::task::spawn_blocking(move || {
                if hub.cold_pass_skip(&s, cutoff, &hosted_ref) {
                    return None;
                }
                if at_budget {
                    return Some(Err("budget"));
                }
                Some(hub.cold_archive_chat_at(&s, Some(cutoff), &hosted_ref, true))
            })
            .await;
            match step {
                Ok(None) => continue,
                Ok(Some(Err("budget"))) => {
                    has_more = true;
                    break;
                }
                Ok(Some(Ok(preview))) => {
                    archived += 1;
                    before += preview.bytes_before;
                    after_bytes += preview.bytes_after;
                    let delay = if self.cold_pass_host_busy() { busy_pause } else { pause };
                    if !delay.is_zero() && !self.shutting_down() {
                        tokio::time::sleep(delay).await;
                    }
                }
                Ok(Some(Err(_))) => {}
                Err(e) => {
                    tracing::warn!("cold archive pass: {e}");
                    break;
                }
            }
        }
        if archived > 0 {
            crate::heap_return::return_freed();
            tracing::info!(
                "cold archive: {archived} idle chats, {before} bytes to {after_bytes}{}",
                if has_more { "; more eligible, continuing after cooldown" } else { "" }
            );
        }
        (archived, has_more)
    }

    /// Synchronous [`Self::cold_pass_async`] for unit tests: archives up to `max_chats` and
    /// `max_bytes` (always allowing the first eligible chat) and reports `(archived, has_more)`.
    #[cfg(test)]
    fn cold_pass_after_capped(
        self: &Arc<Self>,
        after: std::time::Duration,
        max_chats: u64,
        max_bytes: u64,
    ) -> (u64, bool) {
        let cutoff = now_ms().saturating_sub(u64::try_from(after.as_millis()).unwrap_or(u64::MAX));
        let hosted = Self::live_host_sessions();
        let mut sessions = self.sessions();
        sessions.sort_by_key_erased(|s| s.read_meta(|m| m.updated_at));
        let (mut archived, mut before, mut after_bytes, mut has_more) = (0u64, 0u64, 0u64, false);
        for session in sessions {
            if self.shutting_down() {
                break;
            }
            if self.cold_pass_skip(&session, cutoff, &hosted) {
                continue;
            }
            if archived >= max_chats || (archived > 0 && before >= max_bytes) {
                has_more = true;
                break;
            }
            if let Ok(preview) = self.cold_archive_chat_at(&session, Some(cutoff), &hosted, true) {
                archived += 1;
                before += preview.bytes_before;
                after_bytes += preview.bytes_after;
            }
        }
        if archived > 0 {
            crate::heap_return::return_freed();
            tracing::info!("cold archive: {archived} idle chats, {before} bytes to {after_bytes}");
        }
        (archived, has_more)
    }

    /// [`Self::cold_pass_after_capped`] with no cap, for existing unit tests.
    #[cfg(test)]
    fn cold_pass_after(self: &Arc<Self>, after: std::time::Duration) -> u64 {
        self.cold_pass_after_capped(after, u64::MAX, u64::MAX).0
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

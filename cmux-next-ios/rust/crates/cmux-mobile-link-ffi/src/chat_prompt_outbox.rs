//! The agent chat's prompts on their way to the Mac (`cmux_composer_send::chat`): the one send
//! queue for a prompt's text and its attachments. Keyed by `promptId`, written one at a time in
//! tap order once its uploads are on the Mac, a resend once a written one's answer was lost,
//! retried with a jittered, capped backoff, queued while offline and given up past the hold; any
//! pending send can be cancelled, edited, retried now or deleted. Attachments are upload ids
//! (opaque: `AttachmentUploads` starts, retries and tracks each); the Swift chat source reports
//! each upload's end, asks for the next prompt to write, writes it and reports what happened, and
//! cancels the uploads a step names. The outbox decides what goes, as what, and how each prompt
//! looks.
//!
//! One object per chat source, called from the main actor; a mutex keeps it `Sync` for uniffi
//! and is held only for the call. Time is the source's own monotonic clock in milliseconds
//! (`now_ms`, from any origin, never going back), so a test's clock drives the hold too.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use cmux_composer_send::chat::{
    Attachment, CancelStep, DEFAULT_HOLD, DurablePrompt, EditStep, PendingSend, PromptDone, PromptLook,
    PromptOutbox, PromptOutcome, Refusal, ResendState, UploadState, is_transient_refusal,
};
use serde::{Deserialize, Serialize};

/// How a prompt ended.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChatPromptOutcome {
    /// The Mac answered it.
    Sent,
    /// The Mac refused it (nothing ran); the source says why in the Mac's words.
    Refused,
    /// It never left before the hold ran out: nothing ran, the text goes back.
    NotSent,
    /// It was written and its answer never came (or it could not be taken off the Mac's queue):
    /// it may have run.
    MaybeSent,
    /// An attachment's upload failed (the uploader gave up): nothing was written.
    UploadFailed { reason: String },
    /// The person cancelled it before it reached the Mac, or the Mac took it off its queue.
    Cancelled,
}

/// Where one attachment's upload is, as reported (its progress is `AttachmentUploads`').
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChatUploadState {
    Pending,
    Uploaded { mac_path: String },
    Failed { reason: String },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatAttachment {
    pub upload_id: String,
    pub state: ChatUploadState,
}

/// A prompt that ended, with what the composer may get back.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatPromptDone {
    pub prompt_id: String,
    pub outcome: ChatPromptOutcome,
    pub text: String,
    pub attachments: Vec<ChatAttachment>,
    /// Its uploads not on the Mac yet: the source cancels them (empty for one that went).
    pub cancel_upload_ids: Vec<String>,
}

/// An uploaded attachment a prompt goes with.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatUploadedAttachment {
    pub upload_id: String,
    pub mac_path: String,
}

/// One `session/prompt` to write: this `promptId`, with `resend`, its attachments at their Mac
/// paths.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatPromptRequest {
    pub prompt_id: String,
    pub resend: bool,
    pub attempt: u32,
    pub attachments: Vec<ChatUploadedAttachment>,
}

/// What a cancel or delete asks of the source.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChatCancelStep {
    /// It never left: back at once (cancel `done.cancel_upload_ids`).
    Returned { done: ChatPromptDone },
    /// It may be on the Mac: call `_acpmux/queue_remove` for it, then `remove_answered`.
    RemoveOnMac { prompt_id: String },
    /// It is in the Mac's server mailbox: stop following it locally; never call queue removal.
    CancelMailbox { prompt_id: String },
}

/// What an edit did.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChatEditStep {
    /// Edited in place: same id, same place. Cancel the uploads the edit dropped.
    Edited { cancel_upload_ids: Vec<String> },
    /// It may be on the Mac: the edit goes as the new id in its place; remove the old one with
    /// `_acpmux/queue_remove`, then `remove_answered`. Cancel the uploads the edit dropped.
    Replaced { remove_prompt_id: String, cancel_upload_ids: Vec<String> },
}

/// How a prompt looks on screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChatPromptLook {
    /// From the tap on.
    Sent,
    /// Unwritten past the quiet threshold after its uploads: still trying.
    Retrying,
    /// Given up.
    Failed,
}

/// A prompt still on its way, as the chat draws its row, with the actions it has: Stop (its
/// text back in the composer to edit and send again) and Delete always, Send now when offered.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatPendingSend {
    pub prompt_id: String,
    pub text: String,
    /// Its attachments' upload ids.
    pub upload_ids: Vec<String>,
    pub look: ChatPromptLook,
    /// Until it goes again after a "not now", when it waits on one.
    pub retry_in_ms: Option<u64>,
    /// The chat shows its row (attachments, waiting, or being stopped).
    pub shown: bool,
    /// Send now is offered (link up, unwritten, waiting).
    pub can_send_now: bool,
    /// Stopped after it may have reached the Mac: the Mac's removal is awaited.
    pub stopping: bool,
}

fn chat_look(look: PromptLook) -> ChatPromptLook {
    match look {
        PromptLook::Sent => ChatPromptLook::Sent,
        PromptLook::Retrying => ChatPromptLook::Retrying,
        PromptLook::Failed => ChatPromptLook::Failed,
    }
}

fn pending_send(p: PendingSend) -> ChatPendingSend {
    ChatPendingSend {
        prompt_id: p.id,
        text: p.text,
        upload_ids: p.attachments,
        look: chat_look(p.look),
        retry_in_ms: p.retry_in.map(ms_duration),
        shown: p.shown,
        can_send_now: p.can_send_now,
        stopping: p.stopping,
    }
}

/// An unwritten prompt handed to the chat's next source, with its tap.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatPromptTaken {
    pub prompt_id: String,
    pub tapped_ms: u64,
}

struct Inner {
    outbox: PromptOutbox,
    /// `now_ms` 0 on the outbox's clock.
    origin: Instant,
    /// Where held prompts are kept across an app kill ("Keep Sends While Offline"), if on.
    store: Option<Store>,
}

/// The chat's held prompts on disk: one JSON file per chat, rewritten (temp file, then rename)
/// whenever what is held changes, removed when nothing is.
struct Store {
    path: PathBuf,
    /// The source's own encoding of each prompt (what it writes when the prompt goes).
    payloads: HashMap<String, String>,
    /// An instant on the outbox's clock and the wall clock's milliseconds at it.
    anchor: (Instant, u64),
    written: String,
    /// A malformed, unsupported, or unreadable existing file is never replaced.
    persistence_enabled: bool,
}

const STORE_VERSION: u32 = 1;

#[derive(Serialize, Deserialize)]
struct StoreFile {
    v: u32,
    prompts: Vec<StoredPrompt>,
}

#[derive(Serialize, Deserialize)]
struct StoredPrompt {
    id: String,
    text: String,
    resend: bool,
    tapped_wall_ms: u64,
    payload: String,
}

impl Store {
    fn wall_ms(&self, at: Instant) -> u64 {
        let (instant, wall) = self.anchor;
        if at >= instant {
            wall.saturating_add(ms_duration(at - instant))
        } else {
            wall.saturating_sub(ms_duration(instant - at))
        }
    }

    fn instant(&self, wall_ms: u64) -> Instant {
        let (instant, wall) = self.anchor;
        if wall_ms >= wall {
            instant + Duration::from_millis(wall_ms - wall)
        } else {
            instant.checked_sub(Duration::from_millis(wall - wall_ms)).unwrap_or(instant)
        }
    }
}

impl Inner {
    /// Writes what is held now when it changed. Failed writes keep both the old file and the
    /// prompts in memory.
    fn persist(&mut self) {
        let Some(store) = self.store.as_mut() else { return };
        if !store.persistence_enabled {
            return;
        }
        let durable = self.outbox.durable();
        store.payloads.retain(|id, _| durable.iter().any(|d| d.id == *id));
        let prompts: Vec<StoredPrompt> = durable
            .into_iter()
            .map(|d| {
                let payload = store.payloads.get(&d.id).cloned().unwrap_or_default();
                StoredPrompt {
                    tapped_wall_ms: store.wall_ms(d.tapped),
                    id: d.id,
                    text: d.text,
                    resend: d.resend,
                    payload,
                }
            })
            .collect();
        let body = if prompts.is_empty() {
            Ok(String::new())
        } else {
            serde_json::to_string(&StoreFile { v: STORE_VERSION, prompts })
        };
        let Ok(body) = body else { return };
        if body == store.written {
            return;
        }
        let wrote = if body.is_empty() {
            match std::fs::remove_file(&store.path) {
                Ok(()) => true,
                Err(e) => e.kind() == std::io::ErrorKind::NotFound,
            }
        } else {
            write_atomic(&store.path, body.as_bytes()).is_ok()
        };
        if wrote {
            store.written = body;
        }
    }
}

fn write_atomic(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, path)
}

/// A held prompt read back from disk at launch: the source rebuilds what it writes from
/// `payload` (its own encoding).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatRestoredPrompt {
    pub prompt_id: String,
    pub text: String,
    pub resend: bool,
    pub tapped_ms: u64,
    pub payload: String,
}

impl Inner {
    fn at(&self, ms: u64) -> Instant {
        self.origin + Duration::from_millis(ms)
    }

    fn ms(&self, at: Instant) -> u64 {
        u64::try_from(at.saturating_duration_since(self.origin).as_millis()).unwrap_or(u64::MAX)
    }
}

/// What to do after the Mac answered a prompt with an error.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChatRefusal {
    /// The Mac said "not now" (starting, busy, restarting, ...): the prompt goes again after
    /// `retry_in_ms` (attempt `attempt` of the retries) and keeps looking sent or retrying.
    Retry { attempt: u32, retry_in_ms: u64 },
    /// A real refusal: the prompt is given back; its error text is the Mac's own.
    Final { done: ChatPromptDone },
}

/// The quiet window a chat's outbox starts with, in milliseconds: how long a prompt may go with
/// no progress at all before it comes back (one place for every source's default).
#[uniffi::export]
pub fn chat_prompt_default_hold_ms() -> u64 {
    ms_duration(DEFAULT_HOLD)
}

#[derive(uniffi::Object)]
pub struct ChatPromptOutbox {
    inner: Mutex<Inner>,
}

impl ChatPromptOutbox {
    fn inner(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The outbox for a call that may change what is held: kept on disk when it is dropped.
    fn changing(&self) -> Changing<'_> {
        Changing(self.inner())
    }
}

/// A lock whose release writes the held prompts to the store (when there is one and they
/// changed).
struct Changing<'a>(MutexGuard<'a, Inner>);

impl std::ops::Deref for Changing<'_> {
    type Target = Inner;
    fn deref(&self) -> &Inner {
        &self.0
    }
}

impl std::ops::DerefMut for Changing<'_> {
    fn deref_mut(&mut self) -> &mut Inner {
        &mut self.0
    }
}

impl Drop for Changing<'_> {
    fn drop(&mut self) {
        self.0.persist();
    }
}

fn attachment(a: Attachment) -> ChatAttachment {
    let state = match a.state {
        UploadState::Pending => ChatUploadState::Pending,
        UploadState::Uploaded { mac_path } => ChatUploadState::Uploaded { mac_path },
        UploadState::Failed { reason } => ChatUploadState::Failed { reason },
    };
    ChatAttachment { upload_id: a.id, state }
}

fn done(done: PromptDone) -> ChatPromptDone {
    let outcome = match done.outcome {
        PromptOutcome::Sent => ChatPromptOutcome::Sent,
        PromptOutcome::Refused => ChatPromptOutcome::Refused,
        PromptOutcome::NotSent => ChatPromptOutcome::NotSent,
        PromptOutcome::MaybeSent => ChatPromptOutcome::MaybeSent,
        PromptOutcome::UploadFailed { reason } => ChatPromptOutcome::UploadFailed { reason },
        PromptOutcome::Cancelled => ChatPromptOutcome::Cancelled,
    };
    ChatPromptDone {
        prompt_id: done.id,
        outcome,
        text: done.text,
        attachments: done.attachments.into_iter().map(attachment).collect(),
        cancel_upload_ids: done.cancel_uploads,
    }
}

fn cancel_step(step: CancelStep) -> ChatCancelStep {
    match step {
        CancelStep::Returned(d) => ChatCancelStep::Returned { done: done(d) },
        CancelStep::RemoveOnMac { id } => ChatCancelStep::RemoveOnMac { prompt_id: id },
        CancelStep::CancelMailbox { id } => ChatCancelStep::CancelMailbox { prompt_id: id },
    }
}

fn ms_duration(left: Duration) -> u64 {
    u64::try_from(left.as_millis()).unwrap_or(u64::MAX)
}

#[uniffi::export]
impl ChatPromptOutbox {
    /// `hold_ms`: how long a prompt may go with no progress (see `progressed`) before it comes back. `seed`: the retry
    /// jitter's (any value; a random one per source).
    #[uniffi::constructor]
    pub fn new(hold_ms: u64, seed: u64) -> Self {
        Self {
            inner: Mutex::new(Inner {
                outbox: PromptOutbox::new(Duration::from_millis(hold_ms), seed),
                origin: Instant::now(),
                store: None,
            }),
        }
    }

    /// "Keep Sends While Offline": unwritten prompts are held while the link is down, however
    /// long, instead of coming back past the hold (which then bounds only a stall on a live
    /// link). Off by default.
    pub fn set_wait_offline(&self, on: bool) {
        self.inner().outbox.set_wait_offline(on);
    }

    /// Keeps held prompts at `path` (one file per chat) so they survive an app kill, and gives
    /// back the ones a previous run kept there, now queued again in tap order (each one that may
    /// already be on the Mac as a resend: acpmux runs a `promptId` once). `wall_now_ms`: the
    /// wall clock's milliseconds at `now_ms`. Turns on ``set_wait_offline``.
    pub fn open_store(&self, path: String, now_ms: u64, wall_now_ms: u64) -> Vec<ChatRestoredPrompt> {
        let mut inner = self.inner();
        let now = inner.at(now_ms);
        inner.outbox.set_wait_offline(true);
        let mut store = Store {
            path: PathBuf::from(path),
            payloads: HashMap::new(),
            anchor: (now, wall_now_ms),
            written: String::new(),
            persistence_enabled: true,
        };
        let file: Option<StoreFile> = match std::fs::read_to_string(&store.path) {
            Ok(body) => match serde_json::from_str::<StoreFile>(&body) {
                Ok(file) if file.v == STORE_VERSION => {
                    store.written = body;
                    Some(file)
                }
                _ => {
                    store.persistence_enabled = false;
                    None
                }
            },
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
            Err(_) => {
                store.persistence_enabled = false;
                None
            }
        };
        let mut restored = Vec::new();
        for p in file.map(|f| f.prompts).unwrap_or_default() {
            let tapped = store.instant(p.tapped_wall_ms);
            let durable = DurablePrompt { id: p.id.clone(), text: p.text.clone(), resend: p.resend, tapped };
            if inner.outbox.restore(durable, now) {
                store.payloads.insert(p.id.clone(), p.payload.clone());
                restored.push(ChatRestoredPrompt {
                    tapped_ms: inner.ms(tapped),
                    prompt_id: p.id,
                    text: p.text,
                    resend: p.resend,
                    payload: p.payload,
                });
            }
        }
        inner.store = Some(store);
        restored
    }

    /// What the source writes for `prompt_id` (its own encoding), kept beside it on disk. Without
    /// a store, or for a prompt not here, nothing happens.
    pub fn set_payload(&self, prompt_id: String, payload: String) {
        let mut inner = self.inner();
        if let Some(store) = inner.store.as_mut() {
            store.payloads.insert(prompt_id, payload);
        }
        inner.persist();
    }

    pub fn set_hold_ms(&self, hold_ms: u64) {
        self.inner().outbox.set_hold(Duration::from_millis(hold_ms));
    }

    /// The link's state at `now_ms`; coming back, queued prompts go at once, in order.
    pub fn set_link(&self, up: bool, now_ms: u64) {
        let mut inner = self.inner();
        let now = inner.at(now_ms);
        inner.outbox.set_link(up, now);
    }

    /// A tap on Send with its attachments' upload ids (started at pick time). Never waits. False
    /// when this `promptId` is already here.
    pub fn push(
        &self,
        prompt_id: String,
        text: String,
        upload_ids: Vec<String>,
        resend: bool,
        tapped_ms: u64,
        now_ms: u64,
    ) -> bool {
        let mut inner = self.changing();
        let (tapped, now) = (inner.at(tapped_ms), inner.at(now_ms));
        if upload_ids.is_empty() {
            // On the phone this is the prepared payload, handed off after all uploads or the
            // preceding prompt completed. The tap still orders it among the other prompts.
            inner.outbox.push_prepared(prompt_id, text, resend, tapped, now)
        } else {
            inner.outbox.push(prompt_id, text, upload_ids, resend, tapped, now)
        }
    }

    /// The link made progress at `now_ms` (bytes heard from the Mac, a channel bound, a write
    /// taken): prompts waiting their turn keep going; the hold bounds a stall, not a send.
    pub fn progressed(&self, now_ms: u64) {
        let mut inner = self.inner();
        let now = inner.at(now_ms);
        inner.outbox.progressed(now);
    }

    /// The upload `upload_id` took a chunk at `now_ms`: its prompt keeps going.
    pub fn upload_progressed(&self, upload_id: String, now_ms: u64) {
        let mut inner = self.inner();
        let now = inner.at(now_ms);
        inner.outbox.upload_progressed(&upload_id, now);
    }

    /// The upload `upload_id` ended on the Mac at `mac_path`. Unknown ids are ignored.
    pub fn uploaded(&self, upload_id: String, mac_path: String, now_ms: u64) {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        inner.outbox.uploaded(&upload_id, mac_path, now);
    }

    /// The uploader gave up on `upload_id`: the prompt holding it, given up (`UploadFailed`),
    /// with its other uploads to cancel.
    pub fn upload_failed(&self, upload_id: String, reason: String) -> Option<ChatPromptDone> {
        self.changing().outbox.upload_failed(&upload_id, reason).map(done)
    }

    /// The next prompt to write, if one may go now.
    pub fn next_request(&self, now_ms: u64) -> Option<ChatPromptRequest> {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        let request = inner.outbox.next_request(now)?;
        Some(ChatPromptRequest {
            prompt_id: request.id,
            resend: request.resend,
            attempt: request.attempt,
            attachments: request
                .attachments
                .into_iter()
                .map(|(upload_id, mac_path)| ChatUploadedAttachment { upload_id, mac_path })
                .collect(),
        })
    }

    /// Its write took; its answer is awaited.
    pub fn wrote(&self, prompt_id: String) {
        self.changing().outbox.wrote(&prompt_id);
    }

    /// Its write failed: it goes again after a backoff, its wait aged from the failure (first) or moved on by what the write took.
    pub fn write_failed(&self, prompt_id: String, now_ms: u64) {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        inner.outbox.write_failed(&prompt_id, now);
    }

    /// Written, and its answer was lost: it goes again as a resend.
    pub fn lost(&self, prompt_id: String, now_ms: u64) {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        inner.outbox.lost(&prompt_id, now);
    }

    /// The Mac answered it.
    pub fn answered(&self, prompt_id: String) -> Option<ChatPromptDone> {
        self.changing().outbox.answered(&prompt_id).map(done)
    }

    /// The Mac refused it.
    pub fn refused(&self, prompt_id: String) -> Option<ChatPromptDone> {
        self.changing().outbox.refused(&prompt_id).map(done)
    }

    /// The Mac answered it with an error (`origin`, `code`, `reason`: `error.data`'s). A "not now"
    /// (Rust tells: starting, busy, restarting, timed out, native origin ...) is retried after a
    /// backoff of 1 s doubling to 30 s and is not final; only a real refusal gives the prompt
    /// back. `None` when the prompt is not here.
    pub fn refusal(
        &self,
        prompt_id: String,
        origin: Option<String>,
        code: Option<String>,
        reason: Option<String>,
        now_ms: u64,
    ) -> Option<ChatRefusal> {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        let transient = is_transient_refusal(origin.as_deref(), code.as_deref(), reason.as_deref());
        Some(match inner.outbox.refusal(&prompt_id, transient, now)? {
            Refusal::Retry { attempt, retry_in } => {
                ChatRefusal::Retry { attempt, retry_in_ms: ms_duration(retry_in) }
            }
            Refusal::Final(d) => ChatRefusal::Final { done: done(d) },
        })
    }

    /// The Mac's `_cmux/prompt_resend` notice for this prompt: `state` is `sent`, `accepted`,
    /// `retrying` (with `retry_in_ms`) or `refused`. A refusal gives the prompt back (`Some`); the
    /// others only change its look. An unknown state is ignored.
    pub fn resend_notice(
        &self,
        prompt_id: String,
        state: String,
        retry_in_ms: Option<u64>,
        now_ms: u64,
    ) -> Option<ChatPromptDone> {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        let state = ResendState::parse(&state, retry_in_ms)?;
        inner.outbox.resend_notice(&prompt_id, state, now).map(done)
    }

    /// How long until the prompt goes again after a "not now", or none.
    pub fn retry_in_ms(&self, prompt_id: String, now_ms: u64) -> Option<u64> {
        let inner = self.inner();
        inner.outbox.retry_in(&prompt_id, inner.at(now_ms)).map(ms_duration)
    }

    /// The person cancels it, at any point.
    pub fn cancel(&self, prompt_id: String) -> Option<ChatCancelStep> {
        self.changing().outbox.cancel(&prompt_id).map(cancel_step)
    }

    /// The Mac's answer to `_acpmux/queue_remove`: `removed` from its queue, or not.
    pub fn remove_answered(&self, prompt_id: String, removed: bool) -> Option<ChatPromptDone> {
        self.changing().outbox.remove_answered(&prompt_id, removed).map(done)
    }

    /// The mailbox tracker was cancelled locally. The mailbox item may still be applied, so the
    /// returned outcome is `MaybeSent`; this never sends a Mac queue removal.
    pub fn mailbox_cancelled(&self, prompt_id: String) -> Option<ChatPromptDone> {
        self.changing().outbox.mailbox_cancelled(&prompt_id).map(done)
    }

    /// Cancel without a failed mark left behind.
    pub fn delete(&self, prompt_id: String) -> Option<ChatCancelStep> {
        self.changing().outbox.delete(&prompt_id).map(cancel_step)
    }

    /// The person edits it: in place, or (it may be on the Mac) as `new_prompt_id` in its place.
    pub fn edit(
        &self,
        prompt_id: String,
        new_prompt_id: String,
        text: String,
        upload_ids: Vec<String>,
        now_ms: u64,
    ) -> Option<ChatEditStep> {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        Some(match inner.outbox.edit(&prompt_id, new_prompt_id, text, upload_ids, now)? {
            EditStep::Edited { cancel_uploads } => ChatEditStep::Edited { cancel_upload_ids: cancel_uploads },
            EditStep::Replaced { remove, cancel_uploads } => {
                ChatEditStep::Replaced { remove_prompt_id: remove, cancel_upload_ids: cancel_uploads }
            }
        })
    }

    /// The person asks it to go now. False when it is not an unwritten prompt here.
    pub fn retry_now(&self, prompt_id: String, now_ms: u64) -> bool {
        let mut inner = self.inner();
        let now = inner.at(now_ms);
        inner.outbox.retry_now(&prompt_id, now)
    }

    /// Unwritten prompts given up at `now_ms` (all of them once one is past the hold), in order.
    pub fn expire(&self, now_ms: u64) -> Vec<ChatPromptDone> {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        inner.outbox.expire(now).into_iter().map(done).collect()
    }

    /// Gives up on `prompt_id` and every unwritten prompt after it, in order.
    pub fn give_up_from(&self, prompt_id: String) -> Vec<ChatPromptDone> {
        self.changing().outbox.give_up_from(&prompt_id).into_iter().map(done).collect()
    }

    /// Every unwritten prompt that never left, handed over (out of this outbox), in tap order.
    pub fn drain_unwritten(&self) -> Vec<ChatPromptTaken> {
        let mut inner = self.changing();
        let taken = inner.outbox.drain_unwritten();
        taken
            .into_iter()
            .map(|(prompt_id, tapped)| ChatPromptTaken { prompt_id, tapped_ms: inner.ms(tapped) })
            .collect()
    }

    /// How `prompt_id` looks at `now_ms`.
    pub fn look(&self, prompt_id: String, now_ms: u64) -> ChatPromptLook {
        let inner = self.inner();
        chat_look(inner.outbox.look(&prompt_id, inner.at(now_ms)))
    }

    /// Every prompt still on its way at `now_ms`, in tap order, with the actions each has: the
    /// chat's pending rows (no pending send is ever without an exit).
    pub fn pending_sends(&self, now_ms: u64) -> Vec<ChatPendingSend> {
        let inner = self.inner();
        inner.outbox.pending(inner.at(now_ms)).into_iter().map(pending_send).collect()
    }

    /// Its attachments and their uploads' ends, or none.
    pub fn attachments(&self, prompt_id: String) -> Option<Vec<ChatAttachment>> {
        Some(self.inner().outbox.attachments(&prompt_id)?.into_iter().map(attachment).collect())
    }

    /// Forgets a failed prompt's look.
    pub fn forget(&self, prompt_id: String) {
        self.inner().outbox.forget(&prompt_id);
    }

    /// Milliseconds after `now_ms` until something is due (a hold or a retry), or none.
    pub fn next_wake_ms(&self, now_ms: u64) -> Option<u64> {
        let inner = self.inner();
        inner.outbox.next_wake(inner.at(now_ms)).map(ms_duration)
    }

    /// Milliseconds after `now_ms` until a prompt next turns Retrying, or none.
    pub fn next_look_change_ms(&self, now_ms: u64) -> Option<u64> {
        let inner = self.inner();
        inner.outbox.next_look_change(inner.at(now_ms)).map(ms_duration)
    }

    /// The unwritten prompts' ids, in tap order.
    pub fn unwritten(&self) -> Vec<String> {
        self.inner().outbox.unwritten()
    }

    /// Prompts not ended yet.
    pub fn pending(&self) -> u32 {
        u32::try_from(self.inner().outbox.len()).unwrap_or(u32::MAX)
    }

    /// Lets held prompts go to the Mac's server mailbox (a `send` item, its id the `promptId`):
    /// after `after_ms` without the link taking one, at once while the link is down. `None`: off
    /// (the setting is off, or the Mac has no mailbox: see `mailbox_available`).
    pub fn set_mailbox_after_ms(&self, after_ms: Option<u64>) {
        self.inner().outbox.set_mailbox(after_ms.map(Duration::from_millis));
    }

    /// The prompts to post to the mailbox now, in tap order (none goes before an earlier one).
    /// Call `to_mailbox` for each as its post starts.
    pub fn mailbox_due(&self, now_ms: u64) -> Vec<String> {
        let inner = self.inner();
        let now = inner.at(now_ms);
        inner.outbox.mailbox_due(now)
    }

    /// The prompt's mailbox post started: the link writes neither it nor one behind it until
    /// `mailbox_settled`. False when it is not an unwritten prompt here.
    pub fn to_mailbox(&self, prompt_id: String) -> bool {
        self.changing().outbox.to_mailbox(&prompt_id)
    }

    /// The mailbox's last word on the prompt: `applied` (the Mac ran it: done as sent, once), or
    /// not (expired, refused, full, not confirmed: back for the link as a resend, never posted
    /// again). See `mailbox_send_settled` for which tracker states settle.
    pub fn mailbox_settled(&self, prompt_id: String, applied: bool, now_ms: u64) -> Option<ChatPromptDone> {
        let mut inner = self.changing();
        let now = inner.at(now_ms);
        inner.outbox.mailbox_settled(&prompt_id, applied, now).map(done)
    }

    /// The prompts in the mailbox now (their trackers to keep polling), in tap order.
    pub fn in_mailbox(&self) -> Vec<String> {
        self.inner().outbox.in_mailbox()
    }
}

/// How a chat send's mailbox tracker state settles it in the outbox: `Some(true)` the Mac applied
/// it, `Some(false)` it ended unapplied (the link takes it back as a resend), `None` still under
/// way (posting or queued for the Mac). The state string is the value returned by the live API.
#[uniffi::export]
pub fn mailbox_send_settled(state: String) -> Option<bool> {
    match state.as_str() {
        "posting" | "queued" => None,
        "applied" => Some(true),
        "rejected" | "expired" | "not_confirmed" | "full" | "failed" => Some(false),
        _ => Some(false),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_prompt_sent_offline_goes_in_order_once_the_link_is_back_and_resends_after_a_loss() {
        let outbox = ChatPromptOutbox::new(10_000, 1);
        assert!(outbox.push("a".into(), "first".into(), vec![], false, 1_000, 1_000));
        assert!(outbox.push("b".into(), "second".into(), vec![], false, 1_001, 1_001));
        assert_eq!(outbox.next_request(1_002), None, "offline: queued");
        assert_eq!(outbox.unwritten(), vec!["a", "b"]);
        outbox.set_link(true, 1_002);
        let a = outbox.next_request(1_003).unwrap();
        assert_eq!(
            a,
            ChatPromptRequest { prompt_id: "a".into(), resend: false, attempt: 1, attachments: vec![] }
        );
        outbox.wrote("a".into());
        outbox.lost("a".into(), 1_004);
        outbox.set_link(false, 1_004);
        outbox.set_link(true, 1_002);
        let again = outbox.next_request(1_005).unwrap();
        assert_eq!(
            again,
            ChatPromptRequest { prompt_id: "a".into(), resend: true, attempt: 2, attachments: vec![] }
        );
        outbox.wrote("a".into());
        assert_eq!(outbox.next_request(1_005).unwrap().prompt_id, "b");
        assert_eq!(
            outbox.answered("a".into()),
            Some(ChatPromptDone {
                prompt_id: "a".into(),
                outcome: ChatPromptOutcome::Sent,
                text: "first".into(),
                attachments: vec![],
                cancel_upload_ids: vec![]
            })
        );
    }

    #[test]
    fn an_offline_send_goes_to_the_mailbox_once_and_applied_ends_it_as_sent() {
        let outbox = ChatPromptOutbox::new(30_000, 1);
        outbox.set_wait_offline(true);
        assert!(outbox.push("a".into(), "hi".into(), vec![], false, 1_000, 1_000));
        assert!(outbox.mailbox_due(1_001).is_empty(), "off by default");
        outbox.set_mailbox_after_ms(Some(5_000));
        assert_eq!(outbox.mailbox_due(1_001), vec!["a"]);
        assert!(outbox.to_mailbox("a".into()));
        assert_eq!(outbox.in_mailbox(), vec!["a"]);
        outbox.set_link(true, 2_000);
        assert_eq!(outbox.next_request(2_000), None, "the link never writes it too");
        assert_eq!(mailbox_send_settled("queued".into()), None);
        assert_eq!(mailbox_send_settled("expired".into()), Some(false));
        assert_eq!(mailbox_send_settled("applied".into()), Some(true));
        let sent = outbox.mailbox_settled("a".into(), true, 3_000).unwrap();
        assert_eq!(sent.outcome, ChatPromptOutcome::Sent);
        assert_eq!(outbox.mailbox_settled("a".into(), true, 3_001), None, "once");
        assert_eq!(outbox.pending(), 0);
    }

    #[test]
    fn the_sources_clock_drives_the_hold_and_the_look() {
        let outbox = ChatPromptOutbox::new(10_000, 1);
        outbox.push("a".into(), "hi".into(), vec![], false, 5_000, 5_000);
        assert_eq!(outbox.look("a".into(), 6_999), ChatPromptLook::Sent);
        assert_eq!(outbox.next_look_change_ms(5_000), Some(2_000));
        assert_eq!(outbox.look("a".into(), 7_000), ChatPromptLook::Retrying);
        assert_eq!(outbox.next_wake_ms(14_000), Some(1_000));
        assert!(outbox.expire(14_999).is_empty());
        assert_eq!(
            outbox.expire(15_000),
            vec![ChatPromptDone {
                prompt_id: "a".into(),
                outcome: ChatPromptOutcome::NotSent,
                text: "hi".into(),
                attachments: vec![],
                cancel_upload_ids: vec![]
            }]
        );
        assert_eq!(outbox.look("a".into(), 15_000), ChatPromptLook::Failed);
    }

    #[test]
    fn unwritten_prompts_hand_over_with_their_taps() {
        let outbox = ChatPromptOutbox::new(10_000, 1);
        outbox.push("a".into(), "a".into(), vec![], false, 2_000, 2_000);
        outbox.push("b".into(), "b".into(), vec![], false, 2_500, 2_500);
        assert_eq!(
            outbox.drain_unwritten(),
            vec![
                ChatPromptTaken { prompt_id: "a".into(), tapped_ms: 2_000 },
                ChatPromptTaken { prompt_id: "b".into(), tapped_ms: 2_500 },
            ]
        );
        assert_eq!(outbox.pending(), 0);
    }

    #[test]
    fn cancel_mid_upload_hands_text_and_attachments_back_at_once_with_the_upload_to_cancel() {
        let outbox = ChatPromptOutbox::new(10_000, 1);
        outbox.set_link(true, 0);
        assert!(outbox.push("a".into(), "pic".into(), vec!["x".into()], false, 0, 0));
        assert_eq!(
            outbox.cancel("a".into()),
            Some(ChatCancelStep::Returned {
                done: ChatPromptDone {
                    prompt_id: "a".into(),
                    outcome: ChatPromptOutcome::Cancelled,
                    text: "pic".into(),
                    attachments: vec![ChatAttachment {
                        upload_id: "x".into(),
                        state: ChatUploadState::Pending
                    }],
                    cancel_upload_ids: vec!["x".into()],
                }
            })
        );
        assert_eq!(outbox.pending(), 0);
    }

    #[test]
    fn a_written_prompt_is_edited_as_a_new_one_and_removed_on_the_mac() {
        let outbox = ChatPromptOutbox::new(10_000, 1);
        outbox.set_link(true, 0);
        outbox.push("a".into(), "old".into(), vec!["x".into()], false, 0, 0);
        outbox.uploaded("x".into(), "/m/x".into(), 1);
        let r = outbox.next_request(1).unwrap();
        assert_eq!(
            r.attachments,
            vec![ChatUploadedAttachment { upload_id: "x".into(), mac_path: "/m/x".into() }]
        );
        outbox.wrote("a".into());
        assert_eq!(
            outbox.edit("a".into(), "a2".into(), "new".into(), vec!["x".into()], 2),
            Some(ChatEditStep::Replaced { remove_prompt_id: "a".into(), cancel_upload_ids: vec![] })
        );
        assert_eq!(outbox.next_request(2).unwrap().attachments.len(), 1, "x kept its upload");
        assert_eq!(outbox.remove_answered("a".into(), false).unwrap().outcome, ChatPromptOutcome::MaybeSent);
        assert!(!outbox.retry_now("a2".into(), 3), "a2 is being written");
    }

    #[test]
    fn a_not_now_refusal_retries_and_a_real_one_gives_the_prompt_back() {
        assert_eq!(chat_prompt_default_hold_ms(), 30_000);
        let outbox = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 1);
        outbox.set_link(true, 1_000);
        assert!(outbox.push("a".into(), "hi".into(), vec![], false, 1_000, 1_000));
        outbox.next_request(1_000).unwrap();
        outbox.wrote("a".into());
        let busy =
            outbox.refusal("a".into(), None, Some("-32000".into()), Some("hub.starting".into()), 2_000);
        assert_eq!(busy, Some(ChatRefusal::Retry { attempt: 1, retry_in_ms: 1_000 }));
        assert_eq!(outbox.look("a".into(), 2_000), ChatPromptLook::Retrying);
        assert_eq!(outbox.retry_in_ms("a".into(), 2_400), Some(600));
        assert_eq!(outbox.next_request(2_999), None);
        assert!(outbox.next_request(3_000).unwrap().resend);
        outbox.wrote("a".into());
        let native =
            outbox.refusal("a".into(), Some("native".into()), Some("timed_out".into()), None, 40_000);
        assert_eq!(
            native,
            Some(ChatRefusal::Retry { attempt: 2, retry_in_ms: 2_000 }),
            "past 10 s, not given back"
        );
        let real = outbox.refusal("a".into(), None, None, Some("remote.full_access_required".into()), 42_000);
        let Some(ChatRefusal::Final { done }) = real else { panic!("a real refusal is final: {real:?}") };
        assert_eq!(done.outcome, ChatPromptOutcome::Refused);
        assert_eq!(done.text, "hi");
        assert_eq!(outbox.refusal("a".into(), None, None, None, 43_000), None);
    }

    #[test]
    fn the_macs_resend_notices_change_the_look_and_a_refusal_ends_it() {
        let outbox = ChatPromptOutbox::new(30_000, 1);
        outbox.set_link(true, 1_000);
        outbox.push("a".into(), "hi".into(), vec![], false, 1_000, 1_000);
        outbox.next_request(1_000).unwrap();
        outbox.wrote("a".into());
        assert_eq!(outbox.resend_notice("a".into(), "retrying".into(), Some(4_000), 2_000), None);
        assert_eq!(outbox.look("a".into(), 2_000), ChatPromptLook::Retrying);
        assert_eq!(outbox.retry_in_ms("a".into(), 2_000), Some(4_000));
        assert_eq!(outbox.resend_notice("a".into(), "accepted".into(), None, 3_000), None);
        assert_eq!(outbox.look("a".into(), 3_000), ChatPromptLook::Sent);
        assert_eq!(outbox.resend_notice("a".into(), "weird".into(), None, 3_000), None);
        let refused = outbox.resend_notice("a".into(), "refused".into(), None, 4_000).unwrap();
        assert_eq!(refused.outcome, ChatPromptOutcome::Refused);
    }

    // Leo, 2026-12-01: "you can just type and you can just send". A send made offline is kept
    // on disk, survives the app being killed, and goes once, in order, on the next launch.
    #[test]
    fn a_send_kept_on_disk_survives_an_app_kill_and_goes_once_in_order() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("chat.json").to_string_lossy().into_owned();
        let wall = 1_700_000_000_000u64;
        let first = ChatPromptOutbox::new(30_000, 1);
        assert!(first.open_store(path.clone(), 0, wall).is_empty());
        first.set_link(false, 0);
        assert!(first.push("a".into(), "first".into(), vec![], false, 0, 0));
        first.set_payload("a".into(), "{\"blocks\":1}".into());
        assert!(first.push("b".into(), "second".into(), vec![], false, 5, 5));
        first.set_payload("b".into(), "{\"blocks\":2}".into());
        assert!(first.expire(3_600_000).is_empty(), "held offline for an hour");
        drop(first); // the app is killed

        let next = ChatPromptOutbox::new(30_000, 2);
        let restored = next.open_store(path.clone(), 0, wall + 3_600_000);
        assert_eq!(restored.iter().map(|r| r.prompt_id.as_str()).collect::<Vec<_>>(), ["a", "b"]);
        assert_eq!(restored[1].payload, "{\"blocks\":2}");
        next.set_link(true, 10);
        let a = next.next_request(10).expect("a goes first");
        assert_eq!(a.prompt_id, "a");
        next.wrote("a".into());
        assert!(next.answered("a".into()).is_some());
        let b = next.next_request(10).expect("then b");
        assert_eq!(b.prompt_id, "b");
        next.wrote("b".into());
        // Killed again after b was written: b may be on the Mac, so it comes back as a resend.
        drop(next);
        let third = ChatPromptOutbox::new(30_000, 3);
        let again = third.open_store(path.clone(), 0, wall + 3_700_000);
        assert_eq!(again.len(), 1);
        assert!(again[0].resend, "a written prompt goes again only as a resend (acpmux runs it once)");
        third.set_link(true, 1);
        assert!(third.next_request(1).is_some_and(|r| r.resend));
        third.wrote("b".into());
        third.answered("b".into());
        assert!(!std::path::Path::new(&path).exists(), "nothing held, nothing kept");
    }

    #[test]
    fn next_request_persists_the_crash_window_and_keeps_an_empty_payload() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("chat.json").to_string_lossy().into_owned();
        let first = ChatPromptOutbox::new(30_000, 1);
        first.open_store(path.clone(), 0, 1_700_000_000_000);
        first.set_link(true, 0);
        assert!(first.push("a".into(), "typed".into(), vec![], false, 0, 0));
        assert_eq!(first.next_request(1).unwrap().prompt_id, "a");
        drop(first);

        let next = ChatPromptOutbox::new(30_000, 2);
        let restored = next.open_store(path, 0, 1_700_000_000_001);
        assert_eq!(restored.len(), 1, "a crash after handing off the write must not lose it");
        assert_eq!(restored[0].prompt_id, "a");
        assert_eq!(restored[0].payload, "", "payload state is preserved even before preparation fills it");
        assert!(restored[0].resend, "a prompt in the write window must come back safely");
    }

    #[test]
    fn malformed_store_is_preserved_and_not_replaced() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("chat.json");
        let malformed = "{not-json";
        std::fs::write(&path, malformed).expect("malformed store");

        let outbox = ChatPromptOutbox::new(30_000, 1);
        assert!(outbox.open_store(path.to_string_lossy().into_owned(), 0, 1_700_000_000_000).is_empty());
        outbox.push("a".into(), "typed".into(), vec![], false, 0, 0);
        drop(outbox);

        assert_eq!(std::fs::read_to_string(path).expect("store remains"), malformed);
    }

    #[test]
    fn unsupported_store_version_is_preserved_and_not_replaced() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("chat.json");
        let unsupported = r#"{"v":99,"prompts":[]}"#;
        std::fs::write(&path, unsupported).expect("unsupported store");

        let outbox = ChatPromptOutbox::new(30_000, 1);
        assert!(outbox.open_store(path.to_string_lossy().into_owned(), 0, 1_700_000_000_000).is_empty());
        outbox.push("a".into(), "typed".into(), vec![], false, 0, 0);
        drop(outbox);

        assert_eq!(std::fs::read_to_string(path).expect("store remains"), unsupported);
    }
}

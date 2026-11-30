//! Agent chat prompts on their way to the Mac: the chat twin of [`Outbox`](crate::Outbox) and
//! the one send queue for text and attachments.
//!
//! Leo (relayed, 2026-11-24): "we need to absolutely slam the s\*\*\* out of our transport
//! protocols and make them bulletproof." And: "i also couldnt cancel out of the send. i need to
//! be able to do that otherwise i cant edit or anything to retry or delete and remove."
//!
//! [`PromptOutbox`] holds each prompt from tap until its turn ends:
//! - Keyed by `promptId` for life; acpmux runs it once (`hub/mod.rs`, `{duplicate:true}`) and
//!   every attempt after a write is a `resend`, so it never runs twice.
//! - One write at a time, in tap order; offline prompts queue and go when the link returns.
//! - Attachments are opaque upload ids (the phone's `AttachmentUploads`); a prompt goes once
//!   [`PromptOutbox::uploaded`] covers all, never blocking those behind. Push never waits.
//! - Jittered backoff [`RETRY_FIRST`]..[`RETRY_CAP`]; a returning link skips it.
//! - Past the hold: [`PromptOutcome::NotSent`] if unwritten, else [`PromptOutcome::MaybeSent`];
//!   unwritten ones behind it return too.
//! - [`PromptOutbox::cancel`], [`PromptOutbox::edit`], [`PromptOutbox::retry_now`],
//!   [`PromptOutbox::delete`] work anytime; one maybe on the Mac goes via `_acpmux/queue_remove`.
//!   Anything taken back names uploads to cancel.
//! - [`PromptLook`]: sent, retrying after [`RETRYING_AFTER`], failed.
//!
//! No I/O or uploading: the owner (phone chat source) reports and writes.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

/// Max no-progress time before a prompt returns; progress resets it (Leo: "10s timeout for
/// messages being sendsble is a shame. if it's making good progress, it shiukd be allowed to
/// keep going?").
pub const DEFAULT_HOLD: Duration = Duration::from_secs(30);

/// First "not now" retry wait, doubling to [`REFUSAL_RETRY_CAP`] (as the Mac's
/// `_cmux/prompt_resend` outbox).
pub const REFUSAL_RETRY_FIRST: Duration = Duration::from_secs(1);

/// The longest wait between retries after a "not now".
pub const REFUSAL_RETRY_CAP: Duration = Duration::from_secs(30);

/// Retry "not now" this long, then the last answer is final and shown.
pub const REFUSAL_PATIENCE: Duration = Duration::from_secs(300);

/// First retry wait after a failed write or lost answer; doubles.
pub const RETRY_FIRST: Duration = Duration::from_millis(500);

/// The longest wait between retries.
pub const RETRY_CAP: Duration = Duration::from_secs(8);

/// Leo: "they dont need to know that it's updating before they KNOW it's updating".
pub const RETRYING_AFTER: Duration = Duration::from_secs(2);

/// Failed looks kept; oldest dropped first.
pub const FAILED_MEMORY: usize = 64;

/// Uniform in `[d/2, d]`, `d = RETRY_FIRST * 2^(attempt-1)` ≤ [`RETRY_CAP`]; jitter
/// avoids lockstep retries.
pub fn retry_delay(attempt: u32, unit: f64) -> Duration {
    let doublings = attempt.saturating_sub(1).min(16);
    let full = RETRY_FIRST.saturating_mul(1u32 << doublings).min(RETRY_CAP);
    let unit = if unit.is_finite() { unit.clamp(0.0, 1.0) } else { 0.0 };
    full / 2 + (full / 2).mul_f64(unit)
}

/// Unjittered: the person is told this wait ([`PromptOutbox::retry_in`]).
pub fn refusal_delay(attempt: u32) -> Duration {
    let doublings = attempt.saturating_sub(1).min(16);
    REFUSAL_RETRY_FIRST.saturating_mul(1u32 << doublings).min(REFUSAL_RETRY_CAP)
}

/// Error says only "not now" (restarting, busy, draining, host wait, timeout): retried, not
/// given back. `origin: native` is host/transport, not acpmux. Matches the Mac's
/// `AgentPanePromptRelay.transient`.
pub fn is_transient_refusal(
    origin: Option<&str>,
    code: Option<&str>,
    reason: Option<&str>,
) -> bool {
    const MARKERS: [&str; 13] = [
        "busy",
        "unproven",
        "starting",
        "not_ready",
        "notready",
        "restarting",
        "unavailable",
        "loading",
        "timed_out",
        "timeout",
        "not_connected",
        "draining",
        "retry",
    ];
    if origin == Some("native") {
        return true;
    }
    [reason, code].into_iter().flatten().any(|word| {
        let word = word.to_lowercase();
        MARKERS.iter().any(|marker| word.contains(marker))
    })
}

/// What the owner does after an error answer ([`PromptOutbox::refusal`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refusal {
    /// "Not now": retried after `retry_in`, looking [`PromptLook::Retrying`].
    Retry { attempt: u32, retry_in: Duration },
    /// Refused, or past [`REFUSAL_PATIENCE`].
    Final(PromptDone),
}

/// `_cmux/prompt_resend` `state` from the Mac's outbox.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResendState {
    /// On the wire to acpmux.
    Sent,
    /// acpmux took it.
    Accepted,
    /// acpmux said not now: the Mac goes again after `retry_in` (when it says).
    Retrying { retry_in: Option<Duration> },
    /// acpmux refused it for good.
    Refused,
}

impl ResendState {
    /// `None` for an unknown `state`.
    pub fn parse(state: &str, retry_in_ms: Option<u64>) -> Option<ResendState> {
        match state {
            "sent" => Some(ResendState::Sent),
            "accepted" => Some(ResendState::Accepted),
            "retrying" => {
                Some(ResendState::Retrying { retry_in: retry_in_ms.map(Duration::from_millis) })
            }
            "refused" => Some(ResendState::Refused),
            _ => None,
        }
    }
}

/// How a prompt looks on screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PromptLook {
    /// Going, uploading, or briefly waiting.
    Sent,
    /// Long unwritten; still trying.
    Retrying,
    /// Gave up (hold, refusal, upload).
    Failed,
}

/// An upload's end, as its owner reported.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UploadState {
    /// Not reported done yet.
    Pending,
    /// On the Mac at `mac_path`.
    Uploaded { mac_path: String },
    /// The uploader gave up on it with `reason` (after its own retries).
    Failed { reason: String },
}

/// An attachment: upload id and its end.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attachment {
    pub id: String,
    pub state: UploadState,
}

/// How a prompt ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PromptOutcome {
    /// The Mac answered it.
    Sent,
    /// The Mac refused it: nothing ran. Its owner says why (the Mac's own words).
    Refused,
    /// Unwritten at hold's end; nothing ran.
    NotSent,
    /// Written but unanswered, or not dequeued: may have run.
    MaybeSent,
    /// An attachment's upload failed: nothing was written.
    UploadFailed { reason: String },
    /// Cancelled before the Mac, or dequeued.
    Cancelled,
}

/// One prompt that ended, with what the composer may get back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptDone {
    pub id: String,
    pub outcome: PromptOutcome,
    pub text: String,
    pub attachments: Vec<Attachment>,
    /// Uploads not on the Mac, to cancel.
    pub cancel_uploads: Vec<String>,
}

/// A pending prompt as drawn ([`PromptOutbox::pending`]). Always Stop/Delete; Send now
/// ([`PromptOutbox::retry_now`]) on backoff.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingSend {
    pub id: String,
    pub text: String,
    /// Its attachments' upload ids, in order.
    pub attachments: Vec<String>,
    pub look: PromptLook,
    /// Wait left on a "not now" retry.
    pub retry_in: Option<Duration>,
    /// Row shown: attachments, waiting, or stopping. Text that goes at once relies on the
    /// Mac's echo.
    pub shown: bool,
    /// Link up, unwritten and waiting.
    pub can_send_now: bool,
    /// Awaiting the Mac's queue removal.
    pub stopping: bool,
}

/// One `session/prompt` write.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptRequest {
    pub id: String,
    /// Written before; acpmux checks its log.
    pub resend: bool,
    /// This attempt's number, from 1.
    pub attempt: u32,
    /// `(attachment id, Mac path)`, in the prompt's order.
    pub attachments: Vec<(String, String)>,
}

/// What a cancel (or delete, or the old half of an edit) asks of the owner.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CancelStep {
    /// Never left: back as [`PromptOutcome::Cancelled`].
    Returned(PromptDone),
    /// Send `_acpmux/queue_remove`; never resent.
    RemoveOnMac { id: String },
}

/// What an edit did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EditStep {
    /// Never left: replaced in place. `cancel_uploads`: dropped, unfinished uploads.
    Edited { cancel_uploads: Vec<String> },
    /// Maybe on the Mac: edit goes as `new_id`, old one `remove`d from the Mac's queue.
    Replaced { remove: String, cancel_uploads: Vec<String> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    /// Waiting to be written (its uploads first).
    Queued,
    /// Its write is under way.
    Writing,
    /// Written: its answer (the turn's end) is awaited.
    Written,
    /// Maybe on the Mac; removal awaited, never resent.
    Cancelling,
}

#[derive(Debug, Clone)]
struct Entry {
    id: String,
    text: String,
    slots: Vec<Attachment>,
    tapped: Instant,
    /// When its link wait began; hold age counts from it.
    waiting_since: Instant,
    /// Last progress; hold runs from the later of it and `waiting_since` (Leo: "if it's
    /// making good progress, it should be allowed to keep going").
    progress_at: Option<Instant>,
    state: State,
    /// Every attempt from now is a resend (one was written, or it came in as one).
    resend: bool,
    /// An attempt was written, or may have been: it may be on the Mac.
    written_once: bool,
    attempts: u32,
    /// Failures in a row since the last write that took.
    failures: u32,
    /// "Not now" answers in a row from the Mac (it is there, and said to wait).
    refusals: u32,
    /// When the first of them came.
    refused_since: Option<Instant>,
    /// The Mac outbox's own retry time.
    mac_retry_at: Option<Instant>,
    not_before: Option<Instant>,
    /// When the write now under way began (to know what a failed one took).
    write_started: Option<Instant>,
}

impl Entry {
    fn uploaded(&self) -> bool {
        self.slots.iter().all(|s| matches!(s.state, UploadState::Uploaded { .. }))
    }

    /// Since when it has made no progress: its hold is measured from here.
    fn stalled_since(&self) -> Instant {
        crate::progress::stalled_since(self.waiting_since, self.progress_at)
    }

    fn may_be_on_mac(&self) -> bool {
        self.written_once || self.state == State::Writing || self.state == State::Written
    }

    fn done(self, outcome: PromptOutcome) -> PromptDone {
        let cancel_uploads =
            if outcome == PromptOutcome::Sent { Vec::new() } else { unfinished(&self.slots, &[]) };
        PromptDone {
            id: self.id,
            outcome,
            text: self.text,
            attachments: self.slots,
            cancel_uploads,
        }
    }

    fn slots_for(ids: &[String], keep: &[Attachment]) -> Vec<Attachment> {
        ids.iter()
            .map(|id| {
                keep.iter()
                    .find(|s| s.id == *id)
                    .cloned()
                    .unwrap_or(Attachment { id: id.clone(), state: UploadState::Pending })
            })
            .collect()
    }
}

/// Pending uploads not in `kept`.
fn unfinished(slots: &[Attachment], kept: &[String]) -> Vec<String> {
    slots
        .iter()
        .filter(|s| s.state == UploadState::Pending && !kept.contains(&s.id))
        .map(|s| s.id.clone())
        .collect()
}

/// The chat's prompts the Mac has not answered yet, in tap order.
#[derive(Debug, Clone)]
pub struct PromptOutbox {
    hold: Duration,
    link_up: bool,
    entries: VecDeque<Entry>,
    failed: VecDeque<String>,
    rng: u64,
}

impl PromptOutbox {
    /// `seed` drives the retry jitter (a test passes a fixed one).
    pub fn new(hold: Duration, seed: u64) -> PromptOutbox {
        PromptOutbox {
            hold,
            link_up: false,
            entries: VecDeque::new(),
            failed: VecDeque::new(),
            rng: seed,
        }
    }

    pub fn hold(&self) -> Duration {
        self.hold
    }

    pub fn set_hold(&mut self, hold: Duration) {
        self.hold = hold;
    }

    pub fn is_link_up(&self) -> bool {
        self.link_up
    }

    /// Up: queued prompts go at once, no backoff. Down: uploading ones start waiting.
    pub fn set_link(&mut self, up: bool, now: Instant) {
        if up && !self.link_up {
            for entry in &mut self.entries {
                entry.not_before = None;
            }
        }
        if !up && self.link_up {
            let mut behind_upload = false;
            for entry in &mut self.entries {
                if entry.state == State::Queued {
                    behind_upload |= !entry.uploaded();
                    if behind_upload && entry.waiting_since < now {
                        entry.waiting_since = now;
                    }
                }
            }
        }
        self.link_up = up;
    }

    /// A Send tap. `tapped` orders it; it waits from `tapped` if it can go now, else `now`.
    /// False for a known id (no second send).
    pub fn push(
        &mut self,
        id: impl Into<String>,
        text: impl Into<String>,
        attachments: Vec<String>,
        resend: bool,
        tapped: Instant,
        now: Instant,
    ) -> bool {
        self.insert(id.into(), text.into(), attachments, resend, tapped, now).is_some()
    }

    /// Preparation done: tap order kept, hold spent on what remains.
    pub fn push_prepared(
        &mut self,
        id: impl Into<String>,
        text: impl Into<String>,
        resend: bool,
        tapped: Instant,
        now: Instant,
    ) -> bool {
        let Some(entry) = self.insert(id.into(), text.into(), Vec::new(), resend, tapped, now)
        else {
            return false;
        };
        entry.progress_at = Some(now);
        true
    }

    fn insert(
        &mut self,
        id: String,
        text: String,
        attachments: Vec<String>,
        resend: bool,
        tapped: Instant,
        now: Instant,
    ) -> Option<&mut Entry> {
        if self.entries.iter().any(|e| e.id == id) {
            return None;
        }
        self.failed.retain(|f| *f != id);
        let slots = Entry::slots_for(&attachments, &[]);
        let waits = !self.link_up
            || !slots.is_empty()
            || self.entries.iter().any(|e| matches!(e.state, State::Queued | State::Writing));
        let entry = Entry {
            id,
            text,
            slots,
            tapped,
            waiting_since: if waits { now } else { tapped },
            progress_at: None,
            state: State::Queued,
            resend,
            written_once: false,
            attempts: 0,
            failures: 0,
            refusals: 0,
            refused_since: None,
            mac_retry_at: None,
            not_before: None,
            write_started: None,
        };
        let index =
            self.entries.iter().position(|e| e.tapped > tapped).unwrap_or(self.entries.len());
        self.entries.insert(index, entry);
        self.entries.get_mut(index)
    }

    /// Link progress: holds of queued prompts restart, except ones whose own write failed
    /// until a write of theirs takes.
    pub fn progressed(&mut self, now: Instant) {
        for entry in self.entries.iter_mut().filter(|e| e.state == State::Queued && e.failures == 0)
        {
            if entry.progress_at.is_none_or(|at| at < now) {
                entry.progress_at = Some(now);
            }
        }
    }

    /// An upload chunk restarts its prompt's hold; unknown ids ignored.
    pub fn upload_progressed(&mut self, upload: &str, now: Instant) {
        for entry in self.entries.iter_mut().filter(|e| {
            e.state == State::Queued
                && e.slots.iter().any(|s| s.id == upload && s.state == UploadState::Pending)
        }) {
            if entry.progress_at.is_none_or(|at| at < now) {
                entry.progress_at = Some(now);
            }
        }
    }

    /// An upload ended; a prompt's last starts its (and later ones') link wait. Unknown ids ignored.
    pub fn uploaded(&mut self, upload: &str, mac_path: impl Into<String>, now: Instant) {
        let mac_path = mac_path.into();
        let mut finished = None;
        for (index, entry) in self.entries.iter_mut().enumerate() {
            let mut hit = false;
            for slot in entry.slots.iter_mut().filter(|s| s.id == upload) {
                slot.state = UploadState::Uploaded { mac_path: mac_path.clone() };
                hit = true;
            }
            if hit && entry.uploaded() && entry.state == State::Queued && finished.is_none() {
                finished = Some(index);
            }
        }
        let Some(index) = finished else { return };
        for entry in self.entries.iter_mut().skip(index).filter(|e| e.state == State::Queued) {
            if entry.waiting_since < now {
                entry.waiting_since = now;
            }
        }
    }

    /// Its unwritten prompt gives up ([`PromptOutcome::UploadFailed`]); `None` if none.
    pub fn upload_failed(&mut self, upload: &str, reason: impl Into<String>) -> Option<PromptDone> {
        let reason = reason.into();
        let index = self.entries.iter().position(|e| {
            e.state == State::Queued
                && e.slots.iter().any(|s| s.id == upload && s.state == UploadState::Pending)
        })?;
        let mut entry = self.entries.remove(index)?;
        for slot in entry.slots.iter_mut().filter(|s| s.id == upload) {
            slot.state = UploadState::Failed { reason: reason.clone() };
        }
        self.remember_failed(entry.id.clone());
        Some(entry.done(PromptOutcome::UploadFailed { reason }))
    }

    /// First unwritten prompt with uploads done, if link up, nothing writing, backoff over,
    /// within hold (else for [`expire`](Self::expire)).
    pub fn next_request(&mut self, now: Instant) -> Option<PromptRequest> {
        if !self.link_up || self.entries.iter().any(|e| e.state == State::Writing) {
            return None;
        }
        let hold = self.hold;
        // Uploading prompts don't block later ones (Leo, 2026-11-24: a send must never sit
        // blocked behind a load).
        let entry = self.entries.iter_mut().find(|e| e.state == State::Queued && e.uploaded())?;
        if entry.not_before.is_some_and(|at| now < at)
            || now.saturating_duration_since(entry.stalled_since()) >= hold
        {
            return None;
        }
        entry.state = State::Writing;
        entry.attempts = entry.attempts.saturating_add(1);
        entry.not_before = None;
        entry.write_started = Some(now);
        let attachments = entry
            .slots
            .iter()
            .filter_map(|s| match &s.state {
                UploadState::Uploaded { mac_path } => Some((s.id.clone(), mac_path.clone())),
                _ => None,
            })
            .collect();
        Some(PromptRequest {
            id: entry.id.clone(),
            resend: entry.resend,
            attempt: entry.attempts,
            attachments,
        })
    }

    /// Write took: resends from now. Also call [`progressed`](Self::progressed).
    pub fn wrote(&mut self, id: &str) {
        if let Some(entry) = self.entry_mut(id) {
            entry.resend = true;
            entry.written_once = true;
            entry.failures = 0;
            if entry.state == State::Writing {
                entry.state = State::Written;
            }
        }
    }

    /// Write failed: retry after backoff. The hold counts only linkless time (a slow write
    /// mustn't bounce as unreachable): first failure ages from `now`, later ones add the
    /// write's time, so instant failures still expire.
    pub fn write_failed(&mut self, id: &str, now: Instant) {
        if let Some(entry) = self.entry_mut(id) {
            let took =
                entry.write_started.map_or(Duration::ZERO, |at| now.saturating_duration_since(at));
            let moved = if entry.failures == 0 { now } else { entry.waiting_since + took };
            entry.waiting_since = moved.min(now);
            entry.write_started = None;
        }
        self.requeue(id, now, false);
    }

    /// Answer lost: may have run; resent, waiting from `now`.
    pub fn lost(&mut self, id: &str, now: Instant) {
        if let Some(entry) = self.entry_mut(id) {
            entry.resend = true;
            entry.written_once = true;
        }
        self.requeue(id, now, true);
    }

    fn requeue(&mut self, id: &str, now: Instant, from_now: bool) {
        let unit = self.next_unit();
        let Some(entry) = self.entry_mut(id) else { return };
        if entry.state == State::Cancelling {
            return;
        }
        entry.state = State::Queued;
        if from_now {
            entry.waiting_since = now;
        }
        entry.failures = entry.failures.saturating_add(1);
        entry.not_before = Some(now + retry_delay(entry.failures, unit));
    }

    /// The Mac answered (turn ended, or `{duplicate:true}`): sent, even if cancelled too late.
    pub fn answered(&mut self, id: &str) -> Option<PromptDone> {
        let index = self.entries.iter().position(|e| e.id == id)?;
        let entry = self.entries.remove(index)?;
        Some(entry.done(PromptOutcome::Sent))
    }

    /// The Mac refused (error answer, nothing ran); its text goes back.
    pub fn refused(&mut self, id: &str) -> Option<PromptDone> {
        let index = self.entries.iter().position(|e| e.id == id)?;
        let entry = self.entries.remove(index)?;
        self.remember_failed(entry.id.clone());
        Some(entry.done(PromptOutcome::Refused))
    }

    /// An error answer; nothing ran. `transient` ([`is_transient_refusal`]) means "not now":
    /// retry after [`refusal_delay`] (1 s doubling to 30 s), quiet window restarting, looking
    /// [`PromptLook::Retrying`]. A real refusal, or "not now" past [`REFUSAL_PATIENCE`], gives it
    /// back ([`Refusal::Final`], as [`refused`](Self::refused)). `None` when `id` is not here.
    pub fn refusal(&mut self, id: &str, transient: bool, now: Instant) -> Option<Refusal> {
        let entry = self.entries.iter_mut().find(|e| e.id == id)?;
        let since = *entry.refused_since.get_or_insert(now);
        if !transient
            || entry.state == State::Cancelling
            || now.saturating_duration_since(since) >= REFUSAL_PATIENCE
        {
            return self.refused(id).map(Refusal::Final);
        }
        entry.refusals = entry.refusals.saturating_add(1);
        let retry_in = refusal_delay(entry.refusals);
        let retry_at = now + retry_in;
        entry.state = State::Queued;
        entry.write_started = None;
        entry.mac_retry_at = None;
        entry.not_before = Some(retry_at);
        entry.progress_at = Some(entry.progress_at.map_or(retry_at, |at| at.max(retry_at)));
        Some(Refusal::Retry { attempt: entry.refusals, retry_in })
    }

    /// The Mac's prompt outbox reports on a resent prompt (`_cmux/prompt_resend`). Accepted:
    /// awaits its answer (the Mac owns the resend). Retrying: Mac goes again after `retry_in`,
    /// looking [`PromptLook::Retrying`]. Refused: final, [`Some`] with the prompt. Each notice
    /// restarts the quiet window.
    pub fn resend_notice(
        &mut self,
        id: &str,
        state: ResendState,
        now: Instant,
    ) -> Option<PromptDone> {
        if state == ResendState::Refused {
            return self.refused(id);
        }
        let entry = self.entry_mut(id)?;
        if entry.state == State::Cancelling {
            return None;
        }
        entry.resend = true;
        entry.written_once = true;
        entry.state = State::Written;
        entry.not_before = None;
        entry.write_started = None;
        entry.failures = 0;
        entry.progress_at = Some(entry.progress_at.map_or(now, |at| at.max(now)));
        match state {
            ResendState::Retrying { retry_in } => {
                entry.refusals = entry.refusals.saturating_add(1);
                let wait = retry_in.unwrap_or_else(|| refusal_delay(entry.refusals));
                entry.mac_retry_at = Some(now + wait);
            }
            _ => {
                entry.refusals = 0;
                entry.refused_since = None;
                entry.mac_retry_at = None;
            }
        }
        None
    }

    /// Time until `id` retries after a "not now" (ours or the Mac outbox's); `None` if not waiting.
    pub fn retry_in(&self, id: &str, now: Instant) -> Option<Duration> {
        let entry = self.entries.iter().find(|e| e.id == id)?;
        let at = match entry.state {
            State::Queued if entry.refusals > 0 => entry.not_before,
            State::Written => entry.mac_retry_at,
            _ => None,
        }?;
        Some(at.saturating_duration_since(now))
    }

    /// Cancel `id` anytime. Never left: returned at once ([`CancelStep::Returned`]) with uploads
    /// to cancel; maybe on the Mac: never resent, removed there ([`CancelStep::RemoveOnMac`]).
    pub fn cancel(&mut self, id: &str) -> Option<CancelStep> {
        let index = self.entries.iter().position(|e| e.id == id)?;
        let entry = self.entries.get_mut(index)?;
        if entry.may_be_on_mac() {
            entry.state = State::Cancelling;
            return Some(CancelStep::RemoveOnMac { id: entry.id.clone() });
        }
        let entry = self.entries.remove(index)?;
        Some(CancelStep::Returned(entry.done(PromptOutcome::Cancelled)))
    }

    /// Mac's `_acpmux/queue_remove` answer: `removed` ([`PromptOutcome::Cancelled`]) or ran/running
    /// ([`PromptOutcome::MaybeSent`]).
    pub fn remove_answered(&mut self, id: &str, removed: bool) -> Option<PromptDone> {
        let index = self.entries.iter().position(|e| e.id == id && e.state == State::Cancelling)?;
        let entry = self.entries.remove(index)?;
        Some(entry.done(if removed { PromptOutcome::Cancelled } else { PromptOutcome::MaybeSent }))
    }

    /// A cancel without handing text back; forgets its failed look (even if given up).
    pub fn delete(&mut self, id: &str) -> Option<CancelStep> {
        self.forget(id);
        self.cancel(id)
    }

    /// Edit `id` (`attachments`: upload ids; dropped ones named to cancel). Never left: edited in
    /// place ([`EditStep::Edited`]); maybe on the Mac: cancelled there, edit sent as `new_id`
    /// ([`EditStep::Replaced`]). `None` if `id` is not here.
    pub fn edit(
        &mut self,
        id: &str,
        new_id: impl Into<String>,
        text: impl Into<String>,
        attachments: Vec<String>,
        now: Instant,
    ) -> Option<EditStep> {
        let index = self.entries.iter().position(|e| e.id == id)?;
        let text = text.into();
        let entry = self.entries.get_mut(index)?;
        if !entry.may_be_on_mac() {
            let cancel_uploads = unfinished(&entry.slots, &attachments);
            entry.slots = Entry::slots_for(&attachments, &entry.slots);
            entry.text = text;
            entry.waiting_since = now;
            entry.not_before = None;
            entry.failures = 0;
            return Some(EditStep::Edited { cancel_uploads });
        }
        let new_id = new_id.into();
        if new_id == id || self.entries.iter().any(|e| e.id == new_id) {
            return None;
        }
        let old = self.entries.get_mut(index)?;
        old.state = State::Cancelling;
        let cancel_uploads = unfinished(&old.slots, &attachments);
        let replacement = Entry {
            id: new_id,
            text,
            slots: Entry::slots_for(&attachments, &old.slots),
            tapped: old.tapped,
            waiting_since: now,
            progress_at: None,
            state: State::Queued,
            resend: false,
            written_once: false,
            attempts: 0,
            failures: 0,
            refusals: 0,
            refused_since: None,
            mac_retry_at: None,
            not_before: None,
            write_started: None,
        };
        self.entries.insert(index + 1, replacement);
        Some(EditStep::Replaced { remove: id.to_owned(), cancel_uploads })
    }

    /// Send now: ends retry wait, restarts hold. False if `id` is not an unwritten prompt.
    pub fn retry_now(&mut self, id: &str, now: Instant) -> bool {
        let Some(entry) = self.entry_mut(id) else { return false };
        if entry.state != State::Queued {
            return false;
        }
        entry.not_before = None;
        entry.failures = 0;
        entry.refusals = 0;
        entry.refused_since = None;
        entry.waiting_since = now;
        true
    }

    /// If any unwritten prompt is past the hold, all unwritten ones return in tap order. Being
    /// written or written ones wait. With link up, an uploading prompt (and those behind) is not due.
    pub fn expire(&mut self, now: Instant) -> Vec<PromptDone> {
        let hold = self.hold;
        let link_up = self.link_up;
        let mut due = false;
        for entry in self.entries.iter().filter(|e| e.state == State::Queued) {
            if link_up && !entry.uploaded() {
                break;
            }
            if now.saturating_duration_since(entry.stalled_since()) >= hold {
                due = true;
                break;
            }
        }
        if !due {
            return Vec::new();
        }
        self.take_where(|e| e.state == State::Queued)
    }

    /// Gives up on `id` and every later unwritten prompt, in tap order.
    pub fn give_up_from(&mut self, id: &str) -> Vec<PromptDone> {
        let Some(index) = self.entries.iter().position(|e| e.id == id) else { return Vec::new() };
        let mut position = 0usize;
        self.take_where(|e| {
            let here = position;
            position += 1;
            here >= index && e.state == State::Queued
        })
    }

    /// Removes never-sent prompts for the chat's next source, in tap order with tap times.
    pub fn drain_unwritten(&mut self) -> Vec<(String, Instant)> {
        let mut out = Vec::new();
        self.entries.retain(|e| {
            if e.state == State::Queued && !e.written_once {
                out.push((e.id.clone(), e.tapped));
                false
            } else {
                true
            }
        });
        out
    }

    fn take_where(&mut self, mut take: impl FnMut(&Entry) -> bool) -> Vec<PromptDone> {
        let mut done = Vec::new();
        let mut kept = VecDeque::with_capacity(self.entries.len());
        for entry in self.entries.drain(..) {
            if take(&entry) {
                let outcome = if entry.written_once {
                    PromptOutcome::MaybeSent
                } else {
                    PromptOutcome::NotSent
                };
                done.push(entry.done(outcome));
            } else {
                kept.push_back(entry);
            }
        }
        self.entries = kept;
        for d in &done {
            self.remember_failed(d.id.clone());
        }
        done
    }

    /// `id`'s look at `now`; one not held (answered, cancelled, unknown) looks sent.
    pub fn look(&self, id: &str, now: Instant) -> PromptLook {
        if let Some(entry) = self.entries.iter().find(|e| e.id == id) {
            // Mac's "not now" shows at once: its own word it retries.
            let not_now = (entry.state == State::Queued && entry.refusals > 0)
                || (entry.state == State::Written && entry.mac_retry_at.is_some());
            let waiting = not_now
                || (matches!(entry.state, State::Queued | State::Writing)
                    && entry.uploaded()
                    && now.saturating_duration_since(entry.waiting_since) >= RETRYING_AFTER);
            return if waiting { PromptLook::Retrying } else { PromptLook::Sent };
        }
        if self.failed.iter().any(|f| f == id) { PromptLook::Failed } else { PromptLook::Sent }
    }

    /// The prompt's attachments and their uploads' ends, or `None`.
    pub fn attachments(&self, id: &str) -> Option<Vec<Attachment>> {
        self.entries.iter().find(|e| e.id == id).map(|e| e.slots.clone())
    }

    /// Forgets a failed prompt's look (the person dismissed it or sent it again).
    pub fn forget(&mut self, id: &str) {
        self.failed.retain(|f| f != id);
    }

    /// Next due: an unwritten hold, or (link up) the first retry. `None` if nothing waits.
    pub fn next_wake(&self, now: Instant) -> Option<Duration> {
        let mut wake: Option<Instant> = None;
        let mut first_queued = true;
        let mut earlier = |at: Instant| wake = Some(wake.map_or(at, |w: Instant| w.min(at)));
        for entry in self.entries.iter().filter(|e| e.state == State::Queued) {
            if self.link_up && !entry.uploaded() {
                // As in `expire`: it and every one behind it wait for its upload, not the link.
                break;
            }
            earlier(entry.stalled_since() + self.hold);
            if self.link_up
                && first_queued
                && let Some(retry) = entry.not_before
            {
                earlier(retry);
            }
            first_queued = false;
        }
        wake.map(|at| at.saturating_duration_since(now))
    }

    /// When the next prompt turns [`PromptLook::Retrying`] (for the chat's redraw).
    pub fn next_look_change(&self, now: Instant) -> Option<Duration> {
        self.entries
            .iter()
            .filter(|e| matches!(e.state, State::Queued | State::Writing) && e.uploaded())
            .map(|e| e.waiting_since + RETRYING_AFTER)
            .filter(|at| *at > now)
            .min()
            .map(|at| at.saturating_duration_since(now))
    }

    /// The chat's pending rows, in tap order, each with actions (Stop, Delete, Send now); none lacks an exit.
    pub fn pending(&self, now: Instant) -> Vec<PendingSend> {
        self.entries
            .iter()
            .map(|e| {
                let look = self.look(&e.id, now);
                let stopping = e.state == State::Cancelling;
                PendingSend {
                    id: e.id.clone(),
                    text: e.text.clone(),
                    attachments: e.slots.iter().map(|s| s.id.clone()).collect(),
                    look,
                    retry_in: self.retry_in(&e.id, now),
                    shown: !e.slots.is_empty() || look == PromptLook::Retrying || stopping,
                    can_send_now: self.link_up
                        && e.state == State::Queued
                        && look == PromptLook::Retrying,
                    stopping,
                }
            })
            .collect()
    }

    /// The unwritten prompts' ids (queued, uploading or backing off), in tap order.
    pub fn unwritten(&self) -> Vec<String> {
        self.entries.iter().filter(|e| e.state == State::Queued).map(|e| e.id.clone()).collect()
    }

    /// Prompts not ended yet.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    fn entry_mut(&mut self, id: &str) -> Option<&mut Entry> {
        self.entries.iter_mut().find(|e| e.id == id)
    }

    fn remember_failed(&mut self, id: String) {
        self.failed.retain(|f| *f != id);
        self.failed.push_back(id);
        while self.failed.len() > FAILED_MEMORY {
            self.failed.pop_front();
        }
    }

    /// SplitMix64, as a unit in `[0, 1)`.
    fn next_unit(&mut self) -> f64 {
        self.rng = self.rng.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.rng;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^= z >> 31;
        (z >> 11) as f64 / (1u64 << 53) as f64
    }
}

#[cfg(test)]
#[path = "chat_tests.rs"]
mod tests;

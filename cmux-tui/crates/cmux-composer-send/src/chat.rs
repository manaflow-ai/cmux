//! The agent chat's prompts on their way to the Mac: the chat twin of the terminal's
//! [`Outbox`](crate::Outbox), and the one send queue for a prompt's text and its attachments.
//!
//! Leo (relayed, 2026-11-24): "we need to absolutely slam the s\*\*\* out of our transport
//! protocols and make them bulletproof." And: "i also couldnt cancel out of the send. i need to
//! be able to do that otherwise i cant edit or anything to retry or delete and remove."
//!
//! A [`PromptOutbox`] holds each prompt from the tap until the Mac answers it (a prompt's answer
//! is its turn's end):
//!
//! - **One id, for life.** A prompt is keyed by its `promptId`, made at the tap. acpmux runs a
//!   `promptId` once (`hub/mod.rs`, `{duplicate:true}`), so every attempt carries the same id.
//!   Once an attempt was written, every later one is a `resend` (acpmux checks its session log
//!   too), so a prompt whose answer was lost is never run twice.
//! - **In tap order.** One prompt is written at a time, and only the first unwritten one: a later
//!   prompt never goes before an earlier one that has not gone yet, across any number of drops.
//! - **Uploads first, never in the way.** A prompt carries its attachments as upload ids (opaque:
//!   the phone's `AttachmentUploads` starts each at pick time, retries it itself and owns its
//!   progress). The owner reports each upload's end ([`PromptOutbox::uploaded`],
//!   [`PromptOutbox::upload_failed`]); the prompt is written only once all of its are on the Mac.
//!   A push never waits for anything, so the composer is free at the tap; a prompt behind one
//!   still uploading is queued at once and goes after it. Whatever takes a prompt back (cancel,
//!   delete, an edit that drops an attachment, giving up) names the uploads to cancel.
//! - **Offline, it waits.** While the link is down prompts queue; the link coming back sends them
//!   at once, in order. With [`PromptOutbox::set_wait_offline`] (the phone's "Keep Sends While
//!   Offline", off by default) a prompt that never left is not given back while the link is down
//!   at all: the hold counts only time on a live link, from when it came back (Leo, 2026-12-01:
//!   "the typing act itself should not rely on anything, because you can just type and you can
//!   just send"). [`PromptOutbox::durable`] and [`PromptOutbox::restore`] carry such prompts across
//!   an app kill.
//! - **Retries back off.** A write that fails or an answer that is lost goes again after a jittered, capped backoff ([`RETRY_FIRST`] doubling up to [`RETRY_CAP`]);
//!   a link that comes back skips the wait.
//! - **Gives up honestly.** A prompt that waited for the link longer than the hold comes back with
//!   its text and attachments: [`PromptOutcome::NotSent`] when no attempt was written, else
//!   [`PromptOutcome::MaybeSent`] (it may have run: the screen must not invite a second send).
//!   Every unwritten prompt behind it comes back with it, so none goes after an earlier one that
//!   did not.
//! - **The person stays in charge.** Any pending prompt can be cancelled, edited, retried now or
//!   deleted at any point ([`PromptOutbox::cancel`], [`PromptOutbox::edit`],
//!   [`PromptOutbox::retry_now`], [`PromptOutbox::delete`]). One that never left comes back at
//!   once; one that may have reached the Mac is taken off the Mac's queue (`_acpmux/queue_remove`)
//!   and reported as [`PromptOutcome::MaybeSent`] when that is too late.
//! - **A look per prompt** ([`PromptLook`]) for the chat to draw: sent from the tap on,
//!   retrying only after [`RETRYING_AFTER`] without getting out, failed once it gave up.
//!
//! The outbox does no I/O and no uploading. Its owner (the phone's chat source) reports uploads'
//! ends, asks for the next prompt to write, writes it and reports what happened.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

/// The quiet window of a prompt: how long it may go with no progress at all (nothing heard from
/// the Mac, no write taken, no upload chunk) before it comes back to the composer. Each progress
/// starts it over, so it bounds a stall, never a send that is moving (Leo, 2026-11-24: "10s
/// timeout for messages being sendsble is a shame. if it's making good progress, it shiukd be
/// allowed to keep going?"). 30 s as on the Mac, where the same window was 10 s.
pub const DEFAULT_HOLD: Duration = Duration::from_secs(30);

/// The first wait before a prompt goes again after the Mac said "not now" (busy, starting,
/// restarting, ...), doubling to [`REFUSAL_RETRY_CAP`]; the Mac's own `_cmux/prompt_resend`
/// outbox uses the same 1 s to 30 s.
pub const REFUSAL_RETRY_FIRST: Duration = Duration::from_secs(1);

/// The longest wait between retries after a "not now".
pub const REFUSAL_RETRY_CAP: Duration = Duration::from_secs(30);

/// How long a prompt is retried through "not now" answers before the last one is taken as final:
/// a Mac that is still busy after this is not coming back soon, and its own words go to the
/// person.
pub const REFUSAL_PATIENCE: Duration = Duration::from_secs(300);

/// The first retry's wait after a failed write or a lost answer (the chat's old
/// single 500 ms re-flush). Each further failure doubles it.
pub const RETRY_FIRST: Duration = Duration::from_millis(500);

/// The longest wait between retries.
pub const RETRY_CAP: Duration = Duration::from_secs(8);

/// How long a prompt goes unwritten before it looks [`PromptLook::Retrying`]: below it a blip is
/// invisible (Leo: "they dont need to know that it's updating before they KNOW it's updating").
pub const RETRYING_AFTER: Duration = Duration::from_secs(2);

/// Prompts that gave up whose [`PromptLook::Failed`] is remembered (oldest forgotten first).
pub const FAILED_MEMORY: usize = 64;

/// The wait before retry number `attempt` (1 = the first retry), jittered by `unit` in `[0, 1]`:
/// uniform in `[d/2, d]` where `d = RETRY_FIRST * 2^(attempt-1)`, capped at [`RETRY_CAP`]. The
/// jitter keeps many chats that lost one link from writing to the next one in lockstep.
pub fn retry_delay(attempt: u32, unit: f64) -> Duration {
    let doublings = attempt.saturating_sub(1).min(16);
    let full = RETRY_FIRST.saturating_mul(1u32 << doublings).min(RETRY_CAP);
    let unit = if unit.is_finite() { unit.clamp(0.0, 1.0) } else { 0.0 };
    full / 2 + (full / 2).mul_f64(unit)
}

/// The wait before retry number `attempt` (1 = the first) after a "not now": 1 s, 2 s, 4 s ... up
/// to 30 s. Not jittered: the person is told this wait ([`PromptOutbox::retry_in`]).
pub fn refusal_delay(attempt: u32) -> Duration {
    let doublings = attempt.saturating_sub(1).min(16);
    REFUSAL_RETRY_FIRST.saturating_mul(1u32 << doublings).min(REFUSAL_RETRY_CAP)
}

/// Whether an error answer to a prompt only says "not now" (a just-restarted acpmux, a busy or
/// draining one, the host's own wait, a timeout) and never "no": it is retried, not given back.
/// Anything the daemon itself marks `origin: native` is the host or transport talking, not
/// acpmux refusing the prompt. The markers match those of the Mac's prompt outbox
/// (`AgentPanePromptRelay.transient`).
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
    /// "Not now": the prompt goes again after `retry_in` (attempt number `attempt` of the retries).
    /// It stays on screen as sent, looking [`PromptLook::Retrying`].
    Retry { attempt: u32, retry_in: Duration },
    /// A real refusal (or one that went on past [`REFUSAL_PATIENCE`]): the prompt is given back.
    Final(PromptDone),
}

/// What the Mac's prompt outbox says of a prompt it sends again for this phone
/// (`_cmux/prompt_resend`, field `state`).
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
    /// The notice's `state` string (and `retryInMs`), or `None` for a state this does not know.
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
    /// From the tap on, while it goes, uploads, or waits less than [`RETRYING_AFTER`].
    Sent,
    /// Unwritten for [`RETRYING_AFTER`] or more after its uploads: the outbox keeps trying.
    Retrying,
    /// The outbox gave up on it (past the hold, the Mac refused it, its upload failed).
    Failed,
}

/// Where one attachment's upload is, as its owner reported it (its progress is the uploader's).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UploadState {
    /// Not reported done yet.
    Pending,
    /// On the Mac at `mac_path`.
    Uploaded { mac_path: String },
    /// The uploader gave up on it with `reason` (after its own retries).
    Failed { reason: String },
}

/// One attachment of a prompt: its upload id (the uploader's) and its upload's end.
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
    /// No attempt was written before the hold ran out: nothing ran, the text goes back.
    NotSent,
    /// An attempt was written and its answer never came, or it could not be taken off the Mac's
    /// queue: it may have run.
    MaybeSent,
    /// An attachment's upload failed: nothing was written.
    UploadFailed { reason: String },
    /// The person cancelled it before it reached the Mac, or the Mac took it off its queue.
    Cancelled,
}

/// One prompt that ended, with what the composer may get back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptDone {
    pub id: String,
    pub outcome: PromptOutcome,
    pub text: String,
    pub attachments: Vec<Attachment>,
    /// Its uploads not on the Mac yet, for the owner to cancel (empty for one that went).
    pub cancel_uploads: Vec<String>,
}

/// One prompt still on its way, as the chat draws it with what the person can do to it
/// ([`PromptOutbox::pending`]). Every pending send has an exit: Stop ([`PromptOutbox::cancel`],
/// its text back in the composer to edit and send again) and Delete ([`PromptOutbox::delete`])
/// at any point, and Send now ([`PromptOutbox::retry_now`]) while it waits on a backoff.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingSend {
    pub id: String,
    pub text: String,
    /// Its attachments' upload ids, in order.
    pub attachments: Vec<String>,
    pub look: PromptLook,
    /// Until it goes again after a "not now" (its own retry or the Mac's), when it waits on one.
    pub retry_in: Option<Duration>,
    /// The chat shows its row: it has attachments (their upload takes a while), it waits
    /// ([`PromptLook::Retrying`]), or it is being stopped. A text prompt that goes at once shows
    /// no row (its bubble comes with the Mac's echo).
    pub shown: bool,
    /// Send now is offered: the link is up and it is unwritten and waiting (a backoff, a "not now").
    pub can_send_now: bool,
    /// It was stopped after it may have reached the Mac: the Mac's queue removal is awaited.
    pub stopping: bool,
}

/// One attempt to make: write `session/prompt` with this `promptId` and `resend`, its
/// attachments at their Mac paths.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptRequest {
    pub id: String,
    /// An earlier attempt was written (or the person sent it again): acpmux checks its log.
    pub resend: bool,
    /// This attempt's number, from 1.
    pub attempt: u32,
    /// `(attachment id, Mac path)`, in the prompt's order.
    pub attachments: Vec<(String, String)>,
}

/// What a cancel (or delete, or the old half of an edit) asks of the owner.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CancelStep {
    /// It never left: here it is back ([`PromptOutcome::Cancelled`]), with the uploads to cancel
    /// in [`PromptDone::cancel_uploads`].
    Returned(PromptDone),
    /// It may be on the Mac: send `_acpmux/queue_remove` for this `promptId` and report with
    /// [`PromptOutbox::remove_answered`]. It is never sent again.
    RemoveOnMac { id: String },
    /// It is in the Mac's server mailbox: stop following it locally. The mailbox item may still
    /// be applied, so the caller settles it as possibly sent; it is never a Mac queue item.
    CancelMailbox { id: String },
}

/// What an edit did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EditStep {
    /// It never left: its text and attachments are replaced in place, same id, same place.
    /// `cancel_uploads`: uploads it had that the edit dropped and that are not on the Mac yet.
    Edited { cancel_uploads: Vec<String> },
    /// It may be on the Mac: the edit goes as a new prompt (`new_id`) in its place, and the old
    /// one is to be taken off the Mac's queue (`RemoveOnMac`). `cancel_uploads` as for `Edited`.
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
    /// Cancelled after it may have reached the Mac: never sent again; the Mac's queue removal is
    /// awaited.
    Cancelling,
    /// Posted to the Mac's server mailbox ([`PromptOutbox::to_mailbox`]): the Mac applies it once
    /// when it is back, with this id. The link never writes it, nor any prompt behind it, until
    /// the mailbox settles it ([`PromptOutbox::mailbox_settled`]).
    InMailbox,
    /// The person cancelled a mailbox item. Its tracker is kept until the caller settles the
    /// local cancellation so a late mailbox result cannot be mistaken for a normal send.
    CancellingMailbox,
}

#[derive(Debug, Clone)]
struct Entry {
    id: String,
    text: String,
    slots: Vec<Attachment>,
    tapped: Instant,
    /// When it began to wait for the link (its tap, a hold, its uploads ending, the drop that
    /// lost it): its age against the hold.
    waiting_since: Instant,
    /// The last progress toward its send since it began to wait (bytes heard on the link while
    /// it waits its turn, an upload chunk taken): its hold runs from the later of this and
    /// `waiting_since`, so a send that keeps moving is never given up (Leo, 2026-11-24: "if it's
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
    /// The Mac's own outbox said it retries this at the instant (`_cmux/prompt_resend`).
    mac_retry_at: Option<Instant>,
    not_before: Option<Instant>,
    /// When the write now under way began (to know what a failed one took).
    write_started: Option<Instant>,
    /// It went to the mailbox once and came back unapplied: it never goes there again.
    mailbox_tried: bool,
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
        self.written_once || matches!(self.state, State::Writing | State::Written)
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

/// The uploads in `slots` not on the Mac (pending) and not in `kept`: the ones to cancel.
fn unfinished(slots: &[Attachment], kept: &[String]) -> Vec<String> {
    slots
        .iter()
        .filter(|s| s.state == UploadState::Pending && !kept.contains(&s.id))
        .map(|s| s.id.clone())
        .collect()
}

/// A prompt kept across an app kill ([`PromptOutbox::durable`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DurablePrompt {
    pub id: String,
    pub text: String,
    /// It may be on the Mac: it goes again as a resend.
    pub resend: bool,
    pub tapped: Instant,
}

/// The chat's prompts the Mac has not answered yet, in tap order.
#[derive(Debug, Clone)]
pub struct PromptOutbox {
    hold: Duration,
    link_up: bool,
    /// Prompts are held while the link is down instead of given back past the hold.
    wait_offline: bool,
    /// Unwritten prompts go to the Mac's mailbox after this long without the link taking them
    /// (at once while the link is down); `None`: never ([`set_mailbox`](Self::set_mailbox)).
    mailbox_after: Option<Duration>,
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
            wait_offline: false,
            mailbox_after: None,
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

    /// Holds unwritten prompts while the link is down, however long, instead of giving them
    /// back past the hold. The hold still bounds a stall on a live link: it runs from when the
    /// link came back, so a link that is up but takes nothing still gives the text back
    /// honestly.
    pub fn set_wait_offline(&mut self, on: bool) {
        self.wait_offline = on;
    }

    pub fn waits_offline(&self) -> bool {
        self.wait_offline
    }

    /// Lets unwritten prompts go to the Mac's server mailbox ([`mailbox_due`](Self::mailbox_due)):
    /// after `after` without the link taking one, or at once while the link is down. `None` turns
    /// it off (no Mac mailbox, or the setting is off); prompts already there stay there.
    pub fn set_mailbox(&mut self, after: Option<Duration>) {
        self.mailbox_after = after;
    }

    /// The unwritten prompts to post to the mailbox now, in tap order: from the first unwritten
    /// one, each text-only prompt the link has not taken for the bound (or any while the link is
    /// down), each one behind a prompt already there at once (they stay in order). It stops at
    /// one that cannot go (attachments, being written, tried there before, not due yet), so
    /// nothing goes before an earlier prompt. Each one posted is [`to_mailbox`](Self::to_mailbox).
    pub fn mailbox_due(&self, now: Instant) -> Vec<String> {
        let Some(after) = self.mailbox_after else { return Vec::new() };
        let mut due = Vec::new();
        let mut follow = false;
        for entry in &self.entries {
            match entry.state {
                State::Written | State::Cancelling => continue,
                State::InMailbox => {
                    follow = true;
                    continue;
                }
                State::CancellingMailbox => continue,
                State::Writing => break,
                State::Queued => {}
            }
            let waited = now.saturating_duration_since(entry.waiting_since) >= after;
            if !entry.slots.is_empty()
                || entry.mailbox_tried
                || !(follow || !self.link_up || waited)
            {
                break;
            }
            due.push(entry.id.clone());
            follow = true;
        }
        due
    }

    /// The prompt `id` was handed to the mailbox (its post is under way or held there): the link
    /// does not write it, nor any prompt behind it. False when it is not an unwritten prompt here.
    pub fn to_mailbox(&mut self, id: &str) -> bool {
        let Some(entry) = self.entry_mut(id) else { return false };
        if entry.state != State::Queued {
            return false;
        }
        entry.state = State::InMailbox;
        entry.not_before = None;
        true
    }

    /// The mailbox settled the prompt `id`. `applied`: the Mac ran it (as [`answered`](Self::answered)).
    /// Otherwise (expired, refused, full, not confirmed) it is back for the link, as a resend
    /// (the Mac may have it: acpmux runs a `promptId` once), waiting from `now`, never posted to
    /// the mailbox again. `None` when it is not here or was not in the mailbox.
    pub fn mailbox_settled(&mut self, id: &str, applied: bool, now: Instant) -> Option<PromptDone> {
        if self
            .entries
            .iter()
            .any(|entry| entry.id == id && entry.state == State::CancellingMailbox)
        {
            let index = self.entries.iter().position(|e| e.id == id)?;
            let entry = self.entries.remove(index)?;
            return Some(entry.done(PromptOutcome::MaybeSent));
        }
        let entry = self.entry_mut(id)?;
        if applied {
            return self.answered(id);
        }
        if entry.state == State::InMailbox {
            entry.state = State::Queued;
            entry.resend = true;
            entry.written_once = true;
            entry.mailbox_tried = true;
            entry.waiting_since = now;
            entry.progress_at = None;
        }
        None
    }

    /// The prompts in the mailbox now, in tap order.
    pub fn in_mailbox(&self) -> Vec<String> {
        self.entries.iter().filter(|e| e.state == State::InMailbox).map(|e| e.id.clone()).collect()
    }

    /// While the link is down, no hold runs out (``set_wait_offline``).
    fn holds_paused(&self) -> bool {
        self.wait_offline && !self.link_up
    }

    /// The link's state at `now`. Coming back, every queued prompt may go at once, in order (no
    /// backoff wait for a link that is new). Going down, a prompt still uploading (and every one
    /// behind it) begins to wait for the link now.
    pub fn set_link(&mut self, up: bool, now: Instant) {
        if up && !self.link_up {
            let restart = self.wait_offline;
            for entry in &mut self.entries {
                entry.not_before = None;
                // Time offline does not count against the hold: it runs from the link's return.
                if restart && entry.state == State::Queued && entry.waiting_since < now {
                    entry.waiting_since = now;
                }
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

    /// A tap on Send: `id` is its `promptId`, `attachments` its upload ids (each started by the
    /// uploader, reported here when it ends), `resend` the intent's own flag. `tapped` places it among the others; it
    /// waits from `tapped` when it can go at once, else from `now`. Never waits for anything.
    /// False when a prompt with this id is already here (a second push is never a second send).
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

    /// Preparation (including uploads and the previous prompt's handoff) just completed.
    /// Keep tap order, but let this prompt spend its hold on the remaining work.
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
            mailbox_tried: false,
        };
        let index =
            self.entries.iter().position(|e| e.tapped > tapped).unwrap_or(self.entries.len());
        self.entries.insert(index, entry);
        self.entries.get_mut(index)
    }

    /// The link made progress at `now` (bytes heard from the Mac, a channel bound, a write
    /// taken): every unwritten prompt waiting its turn behind it is still moving, so its hold
    /// starts over from `now`. One whose own write failed since it last took is not helped by
    /// other traffic: it keeps its wait until a write of its own takes.
    pub fn progressed(&mut self, now: Instant) {
        for entry in self.entries.iter_mut().filter(|e| e.state == State::Queued && e.failures == 0)
        {
            if entry.progress_at.is_none_or(|at| at < now) {
                entry.progress_at = Some(now);
            }
        }
    }

    /// The upload `upload` took a chunk at `now`: the prompt holding it is moving, so its hold
    /// starts over from `now`. An id no unwritten prompt holds is ignored.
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

    /// The upload `upload` ended on the Mac at `mac_path`. When it was a prompt's last, that
    /// prompt (and every one queued behind it) begins to wait for the link now. An id no prompt
    /// holds (cancelled, or reported twice) is ignored.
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

    /// The uploader gave up on `upload` (after its own retries) with `reason`: the unwritten
    /// prompt holding it gives up ([`PromptOutcome::UploadFailed`], nothing written), naming its
    /// other uploads to cancel. `None` when no unwritten prompt holds it.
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

    /// The next prompt to write: the first unwritten one whose uploads are done (one still
    /// uploading never holds back those behind it), when the link is up, nothing else is
    /// being written, its retry wait is over and it is within the hold (one
    /// past it is for [`expire`](Self::expire), never sent behind the person's back).
    pub fn next_request(&mut self, now: Instant) -> Option<PromptRequest> {
        if !self.link_up || self.entries.iter().any(|e| e.state == State::Writing) {
            return None;
        }
        let hold = self.hold;
        // A prompt still waiting on its uploads does not hold back the ones behind it: text
        // sent after a picked video goes now, and the video's prompt follows once its uploads
        // are on the Mac (Leo, 2026-11-24: a send must never sit blocked behind a load).
        // Nothing goes over the link past a prompt in the mailbox: the Mac runs that one first.
        let entry = self
            .entries
            .iter_mut()
            .find(|e| e.state == State::InMailbox || (e.state == State::Queued && e.uploaded()))?;
        if entry.state == State::InMailbox
            || entry.not_before.is_some_and(|at| now < at)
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

    /// The prompt's write took: its answer is awaited. From now on every attempt is a resend.
    /// A write taking is progress for the ones waiting behind it: call [`progressed`](Self::progressed).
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

    /// The prompt's write failed (the link did not take it): it goes again after a backoff. The
    /// window counts only time without a usable link, never the tap, an upload or a slow write
    /// (a write on a ready link can take longer than the hold, and would bounce at once as
    /// unreachable though the Mac was there). So the first failure ages its wait from `now`, and
    /// a later one moves the wait on by what the failed write took, never restarts it: a write
    /// that fails at once on a link that still says ready keeps its age and comes back after
    /// the hold instead of being held for good.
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

    /// The prompt was written and its answer was lost (the link dropped first): it may have run,
    /// so it goes again as a resend, waiting from `now`.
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

    /// The Mac answered the prompt (its turn ended, or `{duplicate:true}`): sent, even one the
    /// person cancelled too late.
    pub fn answered(&mut self, id: &str) -> Option<PromptDone> {
        let index = self.entries.iter().position(|e| e.id == id)?;
        let entry = self.entries.remove(index)?;
        Some(entry.done(PromptOutcome::Sent))
    }

    /// The Mac refused the prompt (an error answer: nothing ran). Its text goes back.
    pub fn refused(&mut self, id: &str) -> Option<PromptDone> {
        let index = self.entries.iter().position(|e| e.id == id)?;
        let entry = self.entries.remove(index)?;
        self.remember_failed(entry.id.clone());
        Some(entry.done(PromptOutcome::Refused))
    }

    /// The Mac answered the prompt with an error: `transient` (see [`is_transient_refusal`]) says
    /// it only said "not now". Nothing ran either way. A "not now" is not final: the prompt goes
    /// again after [`refusal_delay`] (1 s doubling to 30 s), its quiet window starting over at that
    /// retry (the Mac answered, so the link is moving), and it looks [`PromptLook::Retrying`].
    /// Only a real refusal, or "not now" answers that went on for [`REFUSAL_PATIENCE`], give the
    /// prompt back ([`Refusal::Final`], the same as [`refused`](Self::refused)). `None` when `id`
    /// is not here.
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

    /// The Mac's own prompt outbox told this phone what became of the prompt it sends again
    /// (`_cmux/prompt_resend`). Sent and accepted: it is on the Mac, its answer is awaited (the
    /// Mac's outbox owns the resend, so this one does not write it too). Retrying: the Mac goes
    /// again after `retry_in`, and the prompt looks [`PromptLook::Retrying`] meanwhile. Refused:
    /// final, [`Some`] with the prompt back. Each notice is a word from the Mac, so the quiet
    /// window starts over.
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

    /// How long until the prompt `id` goes again after a "not now" (its own retry, or the Mac's
    /// outbox's), for the chat to say; `None` when it is not waiting on one.
    pub fn retry_in(&self, id: &str, now: Instant) -> Option<Duration> {
        let entry = self.entries.iter().find(|e| e.id == id)?;
        let at = match entry.state {
            State::Queued if entry.refusals > 0 => entry.not_before,
            State::Written => entry.mac_retry_at,
            _ => None,
        }?;
        Some(at.saturating_duration_since(now))
    }

    /// The person cancels the prompt `id`, at any point. One that never left comes back at once
    /// ([`CancelStep::Returned`]) with its uploads to cancel; one that may be on the Mac is never sent
    /// again and is to be taken off the Mac's queue ([`CancelStep::RemoveOnMac`]).
    pub fn cancel(&mut self, id: &str) -> Option<CancelStep> {
        let index = self.entries.iter().position(|e| e.id == id)?;
        let entry = self.entries.get_mut(index)?;
        if entry.state == State::InMailbox {
            entry.state = State::CancellingMailbox;
            return Some(CancelStep::CancelMailbox { id: entry.id.clone() });
        }
        if entry.may_be_on_mac() {
            entry.state = State::Cancelling;
            return Some(CancelStep::RemoveOnMac { id: entry.id.clone() });
        }
        let entry = self.entries.remove(index)?;
        Some(CancelStep::Returned(entry.done(PromptOutcome::Cancelled)))
    }

    /// The mailbox tracker was cancelled locally. The server item may still arrive at the Mac,
    /// so this is necessarily an uncertain outcome rather than a confirmed cancellation.
    pub fn mailbox_cancelled(&mut self, id: &str) -> Option<PromptDone> {
        let index =
            self.entries.iter().position(|e| e.id == id && e.state == State::CancellingMailbox)?;
        let entry = self.entries.remove(index)?;
        Some(entry.done(PromptOutcome::MaybeSent))
    }

    /// The Mac's answer to `_acpmux/queue_remove` for a cancelled prompt: `removed` it from its
    /// queue ([`PromptOutcome::Cancelled`]), or could not (it ran or is running:
    /// [`PromptOutcome::MaybeSent`]).
    pub fn remove_answered(&mut self, id: &str, removed: bool) -> Option<PromptDone> {
        let index = self.entries.iter().position(|e| e.id == id && e.state == State::Cancelling)?;
        let entry = self.entries.remove(index)?;
        Some(entry.done(if removed { PromptOutcome::Cancelled } else { PromptOutcome::MaybeSent }))
    }

    /// Delete: a cancel whose text the owner does not hand back, and its failed look forgotten
    /// (also for one already given up).
    pub fn delete(&mut self, id: &str) -> Option<CancelStep> {
        self.forget(id);
        self.cancel(id)
    }

    /// The person edits the prompt `id`: new `text` and `attachments` (upload ids; ones it had
    /// keep their uploads, the step names dropped ones to cancel). One that never left is edited in place
    /// ([`EditStep::Edited`]); one that may be on the Mac is cancelled there and the edit goes as
    /// the new prompt `new_id` in its place ([`EditStep::Replaced`]). `None` when `id` is not
    /// here.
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
            mailbox_tried: false,
        };
        self.entries.insert(index + 1, replacement);
        Some(EditStep::Replaced { remove: id.to_owned(), cancel_uploads })
    }

    /// The person asks it to go now: its retry wait ends and its hold starts over. False when `id` is not an unwritten prompt here.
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

    /// Unwritten prompts past the hold: when any is, every unwritten one comes back, in tap
    /// order (none goes after an earlier one that did not). One being written waits for its
    /// write; written ones wait for their answers. While the link is up a prompt still uploading
    /// (and every one behind it) is not waiting for the link, so it is not due.
    pub fn expire(&mut self, now: Instant) -> Vec<PromptDone> {
        if self.holds_paused() {
            return Vec::new();
        }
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

    /// Gives up on the prompt `id` now and on every unwritten prompt after it, in tap order.
    pub fn give_up_from(&mut self, id: &str) -> Vec<PromptDone> {
        let Some(index) = self.entries.iter().position(|e| e.id == id) else { return Vec::new() };
        let mut position = 0usize;
        self.take_where(|e| {
            let here = position;
            position += 1;
            here >= index && e.state == State::Queued
        })
    }

    /// Every unwritten prompt that never left, out of this outbox now (the chat's next source
    /// takes them over), in tap order with when each was tapped.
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

    /// How the prompt `id` looks at `now`. One this outbox does not hold (answered, cancelled, or
    /// never here) looks sent.
    pub fn look(&self, id: &str, now: Instant) -> PromptLook {
        if let Some(entry) = self.entries.iter().find(|e| e.id == id) {
            // A "not now" from the Mac shows at once: it is the Mac's own word that it goes again.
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

    /// When something is next due: an unwritten prompt's hold, or (link up) the first one's retry. `None` when nothing waits.
    pub fn next_wake(&self, now: Instant) -> Option<Duration> {
        if self.holds_paused() {
            // Nothing is due until the link comes back (which pumps the owner itself).
            return None;
        }
        let mut wake: Option<Instant> = None;
        let mut first_queued = true;
        let mut earlier = |at: Instant| wake = Some(wake.map_or(at, |w: Instant| w.min(at)));
        for entry in self.entries.iter().filter(|e| e.state == State::Queued) {
            if self.link_up && !entry.uploaded() {
                // As in `expire`: it and every one behind it wait for its upload, not the link.
                break;
            }
            earlier(entry.stalled_since() + self.hold);
            if first_queued
                && let Some(after) = self.mailbox_after
                && entry.slots.is_empty()
                && !entry.mailbox_tried
            {
                earlier(entry.waiting_since + after);
            }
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

    /// Every prompt still on its way, in tap order, with the actions each has (Stop, Delete,
    /// Send now): the chat's pending rows. Nothing here ever lacks an exit.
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

    /// The prompts worth keeping across an app kill, in tap order: every one not being taken
    /// off the Mac whose attachments are all on the Mac (a prompt still uploading has its bytes
    /// only in the uploader's memory). `resend` is set for one that may be on the Mac already:
    /// sent again with its `promptId`, acpmux runs it at most once.
    pub fn durable(&self) -> Vec<DurablePrompt> {
        self.entries
            .iter()
            .filter(|e| e.state != State::Cancelling && e.uploaded())
            .map(|e| DurablePrompt {
                id: e.id.clone(),
                text: e.text.clone(),
                resend: e.resend || e.may_be_on_mac(),
                tapped: e.tapped,
            })
            .collect()
    }

    /// A kept prompt back after a relaunch ([`durable`](Self::durable)): queued in tap order,
    /// waiting from `now`. False when its id is already here.
    pub fn restore(&mut self, prompt: DurablePrompt, now: Instant) -> bool {
        let DurablePrompt { id, text, resend, tapped } = prompt;
        let Some(entry) = self.insert(id, text, Vec::new(), resend, tapped, now) else {
            return false;
        };
        entry.waiting_since = now;
        entry.written_once = resend;
        true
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

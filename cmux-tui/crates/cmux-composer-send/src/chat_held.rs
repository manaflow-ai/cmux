//! The server's mailbox path of the chat's [`PromptOutbox`] (PROTOCOL.md "Store and forward";
//! design: `cmux-next-ios/verify/send-via-server.md`). Off until the owner calls
//! [`PromptOutbox::set_mailbox`]: with the link down, the first unwritten text prompt is handed
//! off ([`PromptOutbox::next_handoff`]) for the owner to seal to the Mac's box key and post under
//! its `promptId`; it is then held, never given up by the hold, until the Mac's signed outcome
//! ([`PromptOutbox::held_settled`]). While an earlier prompt is held, later ones follow it through
//! the mailbox, never past it over the link.

use std::time::Instant;

use super::{PromptDone, PromptOutbox, PromptOutcome, State};

/// One prompt to hand to the server's mailbox: seal `text` to the Mac's box key as a `send` item
/// whose id is `id` (its `promptId`, the same on the link) and post it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Handoff {
    pub id: String,
    pub text: String,
    /// An attempt was written over the link before (it may be on the Mac): acpmux runs a
    /// `promptId` once either way, so this is for the owner's records only.
    pub resend: bool,
}

/// What became of a held prompt, from the Mac's signed outcome as the owner checked it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeldOutcome {
    /// The Mac applied it (or had already, under the same `promptId`): sent.
    Delivered,
    /// The Mac refused it for good (`not_pending`, `refused`, ...): nothing ran.
    Refused,
    /// The server let it expire unsettled: the Mac never took it through the mailbox.
    Expired,
    /// An outcome came without the Mac's valid signature, or the server lost it: it may have run.
    Unconfirmed,
}

impl PromptOutbox {
    /// Whether the server's mailbox can carry this chat's text prompts to its Mac: the feature is
    /// on, the Mac listed `mailbox-send-v1` on its last link, and its box key checks against the
    /// pinned identity key. Off by default: no prompt is handed off until this says so.
    pub fn set_mailbox(&mut self, available: bool) {
        self.mailbox = available;
    }

    pub fn mailbox_available(&self) -> bool {
        self.mailbox
    }

    /// The next prompt to hand to the server's mailbox, held from now on: the first unwritten
    /// prompt whose uploads are done, when the mailbox is available
    /// ([`set_mailbox`](Self::set_mailbox)), nothing is being written, and the link is down or a
    /// prompt before it is already held (so it keeps its place in line). `None` for a prompt with
    /// attachments (it waits for the link, and so do the ones behind it), one whose post failed
    /// for good, or one past the hold (that one is for [`expire`](Self::expire), never sent behind
    /// the person's back). Call it until `None`.
    pub fn next_handoff(&mut self, now: Instant) -> Option<Handoff> {
        if !self.mailbox || self.entries.iter().any(|e| e.state == State::Writing) {
            return None;
        }
        let index = self.entries.iter().position(|e| e.state == State::Queued && e.uploaded())?;
        if self.link_up && !self.held_before(index) {
            return None;
        }
        let hold = self.hold;
        let entry = self.entries.get_mut(index)?;
        if !entry.slots.is_empty()
            || entry.no_mailbox
            || now.saturating_duration_since(entry.stalled_since()) >= hold
        {
            return None;
        }
        entry.state = State::Held;
        entry.held_once = true;
        entry.not_before = None;
        entry.write_started = None;
        Some(Handoff { id: entry.id.clone(), text: entry.text.clone(), resend: entry.resend })
    }

    /// The held prompt `id`'s post never reached the server (refused, or given up after the
    /// owner's own retries): it waits for the link from `now`, under the hold as before, and is
    /// not handed off again. Every prompt held after it stays held (the server has those).
    pub fn handoff_failed(&mut self, id: &str, now: Instant) {
        let Some(entry) = self.entry_mut(id) else { return };
        if entry.state != State::Held {
            return;
        }
        entry.state = State::Queued;
        entry.no_mailbox = true;
        entry.held_once = false;
        entry.waiting_since = now;
        entry.progress_at = None;
    }

    /// The Mac's outcome for the held prompt `id` (or one cancelled while held), as the owner
    /// checked its signature: the prompt ends. `None` when `id` is not held here.
    pub fn held_settled(&mut self, id: &str, outcome: HeldOutcome) -> Option<PromptDone> {
        let index = self.entries.iter().position(|e| {
            e.id == id && (e.state == State::Held || (e.state == State::Cancelling && e.held_once))
        })?;
        let entry = self.entries.remove(index)?;
        let cancelled = entry.state == State::Cancelling;
        let outcome = match outcome {
            HeldOutcome::Delivered => PromptOutcome::Sent,
            HeldOutcome::Refused if cancelled => PromptOutcome::Cancelled,
            HeldOutcome::Refused => PromptOutcome::Refused,
            HeldOutcome::Expired if cancelled => PromptOutcome::Cancelled,
            HeldOutcome::Expired if !entry.written_once => PromptOutcome::NotSent,
            HeldOutcome::Expired | HeldOutcome::Unconfirmed => PromptOutcome::MaybeSent,
        };
        if outcome != PromptOutcome::Sent && outcome != PromptOutcome::Cancelled {
            self.remember_failed(entry.id.clone());
        }
        Some(entry.done(outcome))
    }

    /// The held prompts' ids, in tap order: the ones whose mailbox outcome the owner follows.
    pub fn held(&self) -> Vec<String> {
        self.entries.iter().filter(|e| e.state == State::Held).map(|e| e.id.clone()).collect()
    }

    pub(super) fn held_before(&self, index: usize) -> bool {
        self.entries.iter().take(index).any(|e| e.state == State::Held)
    }
}

#[cfg(test)]
#[path = "chat_held_tests.rs"]
mod tests;

//! The chat outbox's mailbox path for the app (`cmux_composer_send::chat` `next_handoff`,
//! PROTOCOL.md "Store and forward"; design: `cmux-next-ios/verify/send-via-server.md`). Off until
//! the app calls `set_mailbox(true)` (its "Send While Mac Is Away" setting, the Mac listing
//! `mailbox-send-v1`, and a box key that checks against the pinned identity key). The app seals
//! each handoff with `mailbox_build`, drives it with `MailboxTracker`, and reports the Mac's
//! signed outcome with `held_settled`.

use cmux_composer_send::chat::HeldOutcome;

use super::{ChatPromptDone, ChatPromptOutbox, done};

/// One prompt to seal to the Mac's box key as a `send` item under `prompt_id` and post.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatHandoff {
    pub prompt_id: String,
    pub text: String,
    /// It was written over the link before (it may be on the Mac).
    pub resend: bool,
}

/// What became of a held prompt, as the app read the Mac's signed outcome.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChatHeldOutcome {
    /// The Mac applied it.
    Delivered,
    /// The Mac refused it: nothing ran.
    Refused,
    /// The server let it expire unsettled.
    Expired,
    /// No valid signature, or the server lost it: it may have run.
    Unconfirmed,
}

impl From<ChatHeldOutcome> for HeldOutcome {
    fn from(outcome: ChatHeldOutcome) -> Self {
        match outcome {
            ChatHeldOutcome::Delivered => HeldOutcome::Delivered,
            ChatHeldOutcome::Refused => HeldOutcome::Refused,
            ChatHeldOutcome::Expired => HeldOutcome::Expired,
            ChatHeldOutcome::Unconfirmed => HeldOutcome::Unconfirmed,
        }
    }
}

#[uniffi::export]
impl ChatPromptOutbox {
    /// Whether the server's mailbox can carry this chat's text prompts to its Mac. Off by default.
    pub fn set_mailbox(&self, available: bool) {
        self.inner().outbox.set_mailbox(available);
    }

    /// The next prompt to hand to the mailbox (link down, or behind a held one), now held; call
    /// until none.
    pub fn next_handoff(&self, now_ms: u64) -> Option<ChatHandoff> {
        let mut inner = self.inner();
        let now = inner.at(now_ms);
        inner.outbox.next_handoff(now).map(|h| ChatHandoff {
            prompt_id: h.id,
            text: h.text,
            resend: h.resend,
        })
    }

    /// The handoff's post never reached the server: it waits for the link under the hold.
    pub fn handoff_failed(&self, prompt_id: String, now_ms: u64) {
        let mut inner = self.inner();
        let now = inner.at(now_ms);
        inner.outbox.handoff_failed(&prompt_id, now);
    }

    /// The Mac's outcome for a held prompt: it ends. None when it is not held here.
    pub fn held_settled(&self, prompt_id: String, outcome: ChatHeldOutcome) -> Option<ChatPromptDone> {
        self.inner().outbox.held_settled(&prompt_id, outcome.into()).map(done)
    }

    /// The held prompts' ids, in tap order.
    pub fn held(&self) -> Vec<String> {
        self.inner().outbox.held()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_offline_prompt_is_handed_off_once_and_settles_as_sent() {
        let outbox = ChatPromptOutbox::new(10_000, 1);
        assert!(outbox.push("p1".into(), "hi".into(), vec![], false, 0, 0));
        assert_eq!(outbox.next_handoff(1), None);
        outbox.set_mailbox(true);
        let handoff = outbox.next_handoff(1).unwrap();
        assert_eq!(handoff, ChatHandoff { prompt_id: "p1".into(), text: "hi".into(), resend: false });
        assert_eq!(outbox.next_handoff(2), None);
        assert_eq!(outbox.look("p1".into(), 60_000), super::super::ChatPromptLook::Held);
        assert_eq!(outbox.held(), vec!["p1".to_string()]);
        let settled = outbox.held_settled("p1".into(), ChatHeldOutcome::Delivered).unwrap();
        assert_eq!(settled.outcome, super::super::ChatPromptOutcome::Sent);
        assert!(outbox.held().is_empty());
    }
}

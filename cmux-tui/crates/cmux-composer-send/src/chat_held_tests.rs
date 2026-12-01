use std::time::{Duration, Instant};

use crate::chat::*;

fn ms(n: u64) -> Duration {
    Duration::from_millis(n)
}

const TEN: Duration = Duration::from_secs(10);

fn done(id: &str, outcome: PromptOutcome, text: &str) -> PromptDone {
    PromptDone {
        id: id.into(),
        outcome,
        text: text.into(),
        attachments: vec![],
        cancel_uploads: vec![],
    }
}

fn outbox() -> PromptOutbox {
    let mut outbox = PromptOutbox::new(TEN, 7);
    outbox.set_link(true, Instant::now());
    outbox
}

// The server's mailbox (`set_mailbox`): a prompt the person sends while the link is down is
// handed off at once, held by the server for the Mac, and never given up by the hold.

fn offline_with_mailbox() -> PromptOutbox {
    let mut outbox = PromptOutbox::new(TEN, 7);
    outbox.set_mailbox(true);
    outbox
}

fn handoff(id: &str, text: &str, resend: bool) -> Handoff {
    Handoff { id: id.into(), text: text.into(), resend }
}

#[test]
fn the_mailbox_is_off_by_default_and_an_offline_prompt_comes_back_after_the_hold() {
    let t0 = Instant::now();
    let mut outbox = PromptOutbox::new(TEN, 7);
    assert!(!outbox.mailbox_available());
    assert!(outbox.push("p1", "hi", vec![], false, t0, t0));
    assert_eq!(outbox.next_handoff(t0), None);
    assert_eq!(outbox.expire(t0 + TEN), vec![done("p1", PromptOutcome::NotSent, "hi")]);
}

#[test]
fn an_offline_send_is_held_in_order_and_delivered_once_when_the_mac_returns() {
    let t0 = Instant::now();
    let mut outbox = offline_with_mailbox();
    assert!(outbox.push("p1", "one", vec![], false, t0, t0));
    assert!(outbox.push("p2", "two", vec![], false, t0 + ms(1), t0 + ms(1)));
    assert_eq!(outbox.next_handoff(t0 + ms(2)), Some(handoff("p1", "one", false)));
    assert_eq!(outbox.next_handoff(t0 + ms(2)), Some(handoff("p2", "two", false)));
    assert_eq!(outbox.next_handoff(t0 + ms(2)), None);
    assert_eq!(outbox.held(), vec!["p1".to_string(), "p2".to_string()]);
    assert_eq!(outbox.look("p1", t0 + ms(2)), PromptLook::Held);
    // The server holds them: the hold never gives them back.
    assert!(outbox.expire(t0 + TEN * 100).is_empty());
    assert_eq!(outbox.next_wake(t0), None);
    // The link comes back while p2 is still held: p3 follows it through the mailbox, never past it.
    outbox.set_link(true, t0 + ms(10));
    assert_eq!(
        outbox.held_settled("p1", HeldOutcome::Delivered),
        Some(done("p1", PromptOutcome::Sent, "one"))
    );
    assert!(outbox.push("p3", "three", vec![], false, t0 + ms(11), t0 + ms(11)));
    assert_eq!(outbox.next_request(t0 + ms(11)), None);
    assert_eq!(outbox.next_handoff(t0 + ms(11)), Some(handoff("p3", "three", false)));
    assert_eq!(
        outbox.held_settled("p2", HeldOutcome::Delivered),
        Some(done("p2", PromptOutcome::Sent, "two"))
    );
    assert_eq!(
        outbox.held_settled("p3", HeldOutcome::Delivered),
        Some(done("p3", PromptOutcome::Sent, "three"))
    );
    // Nothing held: the link carries the next one again.
    assert!(outbox.push("p4", "four", vec![], false, t0 + ms(12), t0 + ms(12)));
    assert_eq!(outbox.next_handoff(t0 + ms(12)), None);
    assert_eq!(outbox.next_request(t0 + ms(12)).map(|r| r.id), Some("p4".to_string()));
}

#[test]
fn a_duplicate_outcome_or_push_never_sends_twice() {
    let t0 = Instant::now();
    let mut outbox = offline_with_mailbox();
    assert!(outbox.push("p1", "hi", vec![], false, t0, t0));
    assert!(outbox.next_handoff(t0).is_some());
    assert!(!outbox.push("p1", "hi", vec![], false, t0, t0));
    assert_eq!(outbox.next_handoff(t0), None);
    assert!(outbox.held_settled("p1", HeldOutcome::Delivered).is_some());
    assert_eq!(outbox.held_settled("p1", HeldOutcome::Delivered), None);
    // The Mac's echo over the link after the mailbox outcome changes nothing either.
    assert_eq!(outbox.answered("p1"), None);
    assert!(outbox.is_empty());
}

#[test]
fn a_mac_that_never_returns_leaves_the_prompt_held_and_shown_until_the_server_expires_it() {
    let t0 = Instant::now();
    let mut outbox = offline_with_mailbox();
    assert!(outbox.push("p1", "hi", vec![], false, t0, t0));
    assert!(outbox.next_handoff(t0).is_some());
    let later = t0 + Duration::from_secs(3600);
    assert!(outbox.expire(later).is_empty());
    let pending = outbox.pending(later);
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].look, PromptLook::Held);
    assert!(pending[0].shown);
    assert!(!pending[0].can_send_now);
    // Its text goes back once the server says the Mac never took it.
    assert_eq!(
        outbox.held_settled("p1", HeldOutcome::Expired),
        Some(done("p1", PromptOutcome::NotSent, "hi"))
    );
    assert_eq!(outbox.look("p1", later), PromptLook::Failed);
}

#[test]
fn a_prompt_written_before_the_drop_is_held_as_a_resend_and_may_have_run_if_it_expires() {
    let t0 = Instant::now();
    let mut outbox = outbox();
    outbox.set_mailbox(true);
    assert!(outbox.push("p1", "hi", vec![], false, t0, t0));
    assert!(outbox.next_request(t0).is_some());
    outbox.wrote("p1");
    outbox.lost("p1", t0 + ms(100));
    // The link is up: nothing is handed off while the link can carry it.
    assert_eq!(outbox.next_handoff(t0 + ms(100)), None);
    outbox.set_link(false, t0 + ms(200));
    assert_eq!(outbox.next_handoff(t0 + ms(200)), Some(handoff("p1", "hi", true)));
    assert_eq!(
        outbox.held_settled("p1", HeldOutcome::Expired),
        Some(done("p1", PromptOutcome::MaybeSent, "hi"))
    );
}

#[test]
fn an_unconfirmed_or_refused_outcome_is_said_as_such() {
    let t0 = Instant::now();
    let mut outbox = offline_with_mailbox();
    assert!(outbox.push("p1", "a", vec![], false, t0, t0));
    assert!(outbox.push("p2", "b", vec![], false, t0 + ms(1), t0 + ms(1)));
    assert!(outbox.next_handoff(t0).is_some());
    assert!(outbox.next_handoff(t0).is_some());
    assert_eq!(
        outbox.held_settled("p1", HeldOutcome::Unconfirmed),
        Some(done("p1", PromptOutcome::MaybeSent, "a"))
    );
    assert_eq!(
        outbox.held_settled("p2", HeldOutcome::Refused),
        Some(done("p2", PromptOutcome::Refused, "b"))
    );
}

#[test]
fn a_prompt_with_attachments_waits_for_the_link_and_keeps_its_place() {
    let t0 = Instant::now();
    let mut outbox = offline_with_mailbox();
    assert!(outbox.push("p1", "pic", vec!["u1".into()], false, t0, t0));
    outbox.uploaded("u1", "/mac/u1", t0 + ms(1));
    assert!(outbox.push("p2", "text", vec![], false, t0 + ms(2), t0 + ms(2)));
    assert_eq!(outbox.next_handoff(t0 + ms(3)), None);
    outbox.set_link(true, t0 + ms(4));
    assert_eq!(outbox.next_request(t0 + ms(4)).map(|r| r.id), Some("p1".to_string()));
}

#[test]
fn a_failed_post_waits_for_the_link_under_the_hold_and_is_not_handed_off_again() {
    let t0 = Instant::now();
    let mut outbox = offline_with_mailbox();
    assert!(outbox.push("p1", "hi", vec![], false, t0, t0));
    assert!(outbox.next_handoff(t0).is_some());
    outbox.handoff_failed("p1", t0 + ms(500));
    assert_eq!(outbox.next_handoff(t0 + ms(600)), None);
    assert!(outbox.held().is_empty());
    assert!(outbox.expire(t0 + ms(500) + TEN - ms(1)).is_empty());
    assert_eq!(outbox.expire(t0 + ms(500) + TEN), vec![done("p1", PromptOutcome::NotSent, "hi")]);
}

#[test]
fn a_held_prompt_stopped_by_the_person_is_taken_off_the_mac_or_delivered() {
    let t0 = Instant::now();
    let mut outbox = offline_with_mailbox();
    assert!(outbox.push("p1", "a", vec![], false, t0, t0));
    assert!(outbox.push("p2", "b", vec![], false, t0 + ms(1), t0 + ms(1)));
    assert!(outbox.next_handoff(t0).is_some());
    assert!(outbox.next_handoff(t0).is_some());
    assert_eq!(outbox.cancel("p1"), Some(CancelStep::RemoveOnMac { id: "p1".into() }));
    assert_eq!(outbox.cancel("p2"), Some(CancelStep::RemoveOnMac { id: "p2".into() }));
    // Too late for p1 (the Mac ran it); p2 never reached it.
    assert_eq!(
        outbox.held_settled("p1", HeldOutcome::Delivered),
        Some(done("p1", PromptOutcome::Sent, "a"))
    );
    assert_eq!(
        outbox.held_settled("p2", HeldOutcome::Expired),
        Some(done("p2", PromptOutcome::Cancelled, "b"))
    );
}

#[test]
fn a_prompt_past_the_hold_is_never_handed_off_behind_the_persons_back() {
    let t0 = Instant::now();
    let mut outbox = PromptOutbox::new(TEN, 7);
    assert!(outbox.push("p1", "hi", vec![], false, t0, t0));
    outbox.set_mailbox(true);
    assert_eq!(outbox.next_handoff(t0 + TEN), None);
    assert_eq!(outbox.expire(t0 + TEN), vec![done("p1", PromptOutcome::NotSent, "hi")]);
}

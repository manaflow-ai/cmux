//! The send outbox's rules (send_outbox.rs), one case per way the link fails a
//! send: down mid-send, a lost reply, a reconnect, a duplicate resend, a
//! refusal and the wait limit.

use super::*;

fn link(code: &str) -> SendFailure {
    SendFailure { domain: "link".into(), code: code.into(), message: format!("{code} on the link") }
}

fn backend(code: &str, message: &str) -> SendFailure {
    SendFailure { domain: "backend".into(), code: code.into(), message: message.into() }
}

fn sending(id: &str) -> OutboxChange {
    OutboxChange { client_id: id.into(), row: OutboxRow::Sending }
}

fn waiting(id: &str) -> OutboxChange {
    OutboxChange { client_id: id.into(), row: OutboxRow::Waiting }
}

const MINUTE: u64 = 60_000;

/// 2026-12-05 04:41: the link died while a send was out. Before: Not Delivered
/// after the 15 s reply deadline. Now it waits, the dead attempt's late error
/// changes nothing, and the next link sends it once.
#[test]
fn link_down_mid_send_waits_and_goes_out_on_reconnect() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.connected(true, 0);
    assert!(outbox.sending("a", 1_000).send.is_empty(), "the store sends a new message itself");

    let down = outbox.connected(false, 2_000);
    assert_eq!(down.changes, vec![waiting("a")]);
    assert!(down.send.is_empty());
    assert_eq!(down.wake_at_ms, Some(1_000 + WAIT_LIMIT_MS), "only the limit waits on time");

    // The attempt on the dead link ends with its reply timeout: still waiting, never Not Delivered.
    let late = outbox.failed("a", &link("reply_timeout"), 16_000);
    assert!(late.changes.is_empty());
    assert_eq!(outbox.row("a"), Some(OutboxRow::Waiting));

    let up = outbox.connected(true, 84_000);
    assert_eq!(up.send, vec!["a".to_owned()]);
    assert_eq!(up.changes, vec![sending("a")]);
    outbox.delivered("a");
    assert_eq!(outbox.row("a"), None);
    assert!(outbox.pending().is_empty());
}

/// The Mac took the message but its answer was lost (the link stayed up):
/// the message waits, then goes out again under the same id after a backoff;
/// the Mac replays it, so it is delivered once.
#[test]
fn a_lost_reply_resends_after_a_backoff() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.connected(true, 0);
    outbox.sending("a", 0);
    let lost = outbox.failed("a", &link("reply_timeout"), 15_000);
    assert_eq!(lost.changes, vec![waiting("a")]);
    assert_eq!(lost.wake_at_ms, Some(17_000), "first resend 2 s later");
    assert!(outbox.tick(16_999).send.is_empty());
    let due = outbox.tick(17_000);
    assert_eq!(due.send, vec!["a".to_owned()]);

    // Lost again: the backoff doubles.
    let again = outbox.failed("a", &link("reply_timeout"), 32_000);
    assert_eq!(again.wake_at_ms, Some(36_000));
    outbox.delivered("a");
    assert!(outbox.tick(40_000).send.is_empty());
}

/// Messages that waited go out in the order they were sent.
#[test]
fn a_reconnect_sends_what_waited_oldest_first() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    for (at, id) in ["a", "b", "c"].iter().enumerate() {
        outbox.sending(id, at as u64);
        outbox.failed(id, &backend("-1", "Chief isn't connected to a Mac"), at as u64 + 1);
    }
    assert_eq!(outbox.pending(), vec!["a", "b", "c"]);
    let up = outbox.connected(true, 30_000);
    assert_eq!(up.send, vec!["a".to_owned(), "b".to_owned(), "c".to_owned()]);
}

/// One attempt at a time: a send already in flight is never sent again by a
/// second tap, a reconnect or a tick, so the Mac never sees two attempts race.
#[test]
fn a_message_in_flight_is_never_sent_twice() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.connected(true, 0);
    outbox.sending("a", 0);
    assert_eq!(outbox.sending("a", 10), OutboxPlan::default());
    assert!(outbox.connected(true, 20).send.is_empty());
    assert!(outbox.tick(60_000).send.is_empty());
    assert_eq!(outbox.row("a"), Some(OutboxRow::Sending));
}

/// Down, up, down, up: each reconnect sends what waits once, and nothing the
/// previous link is still answering.
#[test]
fn a_flapping_link_resends_each_message_once_per_link() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.sending("a", 0);
    outbox.failed("a", &link("closed"), 100);
    let mut sent = 0;
    for round in 0..3u64 {
        let up = outbox.connected(true, 1_000 + round * 10_000);
        sent += up.send.len();
        assert!(
            outbox.connected(true, 1_001 + round * 10_000).send.is_empty(),
            "a repeated connect sends nothing new"
        );
        outbox.connected(false, 2_000 + round * 10_000);
    }
    assert_eq!(sent, 3, "once per link");
    assert_eq!(outbox.row("a"), Some(OutboxRow::Waiting));
}

/// The Mac said no: Not Delivered at once, with its reason; nothing resends it.
#[test]
fn a_refusal_is_not_delivered_and_never_resent() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.connected(true, 0);
    outbox.sending("a", 0);
    let refused = outbox.failed("a", &backend("-32000", "idempotency_conflict: key reused"), 50);
    assert_eq!(
        refused.changes,
        vec![OutboxChange {
            client_id: "a".into(),
            row: OutboxRow::Refused { message: "idempotency_conflict: key reused".into() }
        }]
    );
    assert_eq!(refused.wake_at_ms, None);
    outbox.connected(false, 100);
    assert!(outbox.connected(true, 200).send.is_empty());
    assert!(outbox.tick(WAIT_LIMIT_MS * 2).send.is_empty());
    assert!(outbox.pending().is_empty());
    assert_eq!(
        outbox.row("a"),
        Some(OutboxRow::Refused { message: "idempotency_conflict: key reused".into() })
    );
}

/// A message waits 10 minutes from its send, then is Not Delivered; Try Again
/// sends it under the same id and starts the wait over.
#[test]
fn the_wait_limit_ends_in_not_delivered_and_try_again_restarts_it() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.sending("a", 0);
    let waiting_plan = outbox.failed("a", &link("closed"), 1_000);
    assert_eq!(waiting_plan.wake_at_ms, Some(WAIT_LIMIT_MS));
    assert!(outbox.tick(WAIT_LIMIT_MS - 1).changes.is_empty());
    let expired = outbox.tick(WAIT_LIMIT_MS);
    assert_eq!(expired.changes, vec![OutboxChange { client_id: "a".into(), row: OutboxRow::TimedOut }]);
    assert!(outbox.connected(true, WAIT_LIMIT_MS + 1).send.is_empty(), "Not Delivered waits for Try Again");

    let again = outbox.sending("a", 20 * MINUTE);
    assert_eq!(again.changes, vec![sending("a")]);
    let lost = outbox.failed("a", &link("reply_timeout"), 20 * MINUTE + 15_000);
    assert_eq!(lost.changes, vec![waiting("a")], "the wait started over at Try Again");
}

/// A message that waited past the limit while the link was down is Not
/// Delivered when the link comes back, not sent.
#[test]
fn a_reconnect_after_the_limit_does_not_send_a_stale_message() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.sending("a", 0);
    outbox.failed("a", &link("closed"), 1);
    let up = outbox.connected(true, WAIT_LIMIT_MS + 5);
    assert!(up.send.is_empty());
    assert_eq!(up.changes, vec![OutboxChange { client_id: "a".into(), row: OutboxRow::TimedOut }]);
}

/// A late failure of an attempt the outbox already let go (the Mac's event or
/// page delivered the message first, or it was deleted) never brings it back.
#[test]
fn a_late_failure_after_delivery_changes_nothing() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.connected(true, 0);
    outbox.sending("a", 0);
    outbox.delivered("a");
    let plan = outbox.failed("a", &link("reply_timeout"), 15_000);
    assert_eq!(plan, OutboxPlan::default());
    assert_eq!(outbox.row("a"), None);
    assert!(outbox.connected(true, 20_000).send.is_empty());
}

/// Deleted for me while waiting: gone, never sent again.
#[test]
fn a_dropped_message_is_never_sent() {
    let mut outbox = Outbox::new(WAIT_LIMIT_MS);
    outbox.sending("a", 0);
    outbox.failed("a", &link("closed"), 1);
    outbox.dropped("a");
    assert!(outbox.connected(true, 10).send.is_empty());
}

#[test]
fn failures_that_pass_and_refusals() {
    for failure in [
        link("reply_timeout"),
        link("closed"),
        link("write_timeout"),
        link("no-link"),
        link("unknown_request"),
        backend("-1", "Chief isn't connected to a Mac"),
        backend("-4", "conversation-op returned no message"),
        SendFailure { domain: "network".into(), code: "-1009".into(), message: "offline".into() },
        SendFailure { domain: "cancelled".into(), code: String::new(), message: String::new() },
    ] {
        assert_eq!(send_failure_kind(failure.clone()), SendFailureKind::Passing, "{failure:?}");
    }
    for failure in [
        backend("-32000", "forbidden: not this phone's"),
        backend("-2", "Chief hasn't started on this Mac yet."),
        backend("-32601", "Your Mac is offline. Only text can wait for it."),
        backend("-32700", "bad reply to conversation-op"),
        SendFailure { domain: "other".into(), code: "DecodingError".into(), message: "bad".into() },
    ] {
        assert_eq!(send_failure_kind(failure.clone()), SendFailureKind::Refusal, "{failure:?}");
    }
}

#[test]
fn the_backoff_doubles_then_holds_at_30_seconds() {
    assert_eq!(
        (1..=7).map(retry_delay_ms).collect::<Vec<_>>(),
        vec![2_000, 4_000, 8_000, 16_000, 30_000, 30_000, 30_000]
    );
    assert_eq!(retry_delay_ms(0), 2_000);
}

/// The shared object keeps one outbox across calls (the phone's stores come and go).
#[test]
fn the_shared_object_keeps_state_across_calls() {
    let outbox = SendOutbox::with_limit(1_000);
    outbox.sending("a".into(), 0);
    outbox.failed("a".into(), link("closed"), 10);
    assert_eq!(outbox.pending(), vec!["a".to_owned()]);
    assert_eq!(
        outbox.tick(1_000).changes,
        vec![OutboxChange { client_id: "a".into(), row: OutboxRow::TimedOut }]
    );
    assert_eq!(SendOutbox::new().tick(0), OutboxPlan::default());
}

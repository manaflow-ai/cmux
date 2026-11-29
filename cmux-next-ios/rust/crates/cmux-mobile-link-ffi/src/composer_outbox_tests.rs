use super::*;

fn caps(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

#[test]
fn a_send_before_the_first_attach_waits_then_goes_as_one_keyed_request() {
    let outbox = ComposerOutbox::new("phone-1".into(), 30_000);
    let seq = outbox.push("ls -la".into(), true, 1_000);
    assert_eq!(outbox.next_request(), None, "no daemon attached yet: it waits");
    assert!(outbox.set_capabilities(caps(&["send-key-v1", "send-expect-agent-v1"])));
    let request = outbox.next_request().expect("a request once attached");
    assert_eq!(request.seq, seq);
    let params: serde_json::Value = serde_json::from_str(&request.params_json).unwrap();
    assert_eq!(params["text"], "ls -la");
    assert_eq!(params["paste"], true);
    assert_eq!(params["submit"], true);
    assert_eq!(params["key"], "phone-1-1");
}

#[test]
fn a_lost_answer_goes_again_under_the_same_key_on_the_next_channel() {
    let outbox = ComposerOutbox::new("phone-1".into(), 30_000);
    outbox.set_capabilities(caps(&["send-key-v1"]));
    let seq = outbox.push("echo hi".into(), true, 1_000);
    let first = outbox.next_request().unwrap();
    outbox.link_lost();
    let again = outbox.next_request().unwrap();
    assert_eq!(first, again, "same request, same key");
    let params: serde_json::Value = serde_json::from_str(&again.params_json).unwrap();
    assert_eq!(params["text"], "echo hi\r", "text and Return in one write");
    assert_eq!(
        outbox.answer(seq, ComposerSendAnswer::Applied),
        Some(ComposerSendDone { seq, outcome: ComposerSendOutcome::Sent })
    );
    assert_eq!(outbox.pending(), 0);
}

#[test]
fn the_sessions_clock_drives_the_hold() {
    let outbox = ComposerOutbox::new("phone-1".into(), 30_000);
    let seq = outbox.push("make".into(), true, 1_000_000);
    assert_eq!(outbox.next_deadline_ms(1_010_000), Some(20_000));
    assert!(outbox.expire(1_029_999).is_empty());
    assert_eq!(
        outbox.expire(1_030_000),
        vec![ComposerSendDone { seq, outcome: ComposerSendOutcome::NotSent { text: "make".into() } }]
    );
}

#[test]
fn typed_keys_wait_for_a_link_then_go_as_bytes_under_one_key_again_after_a_loss() {
    let outbox = ComposerOutbox::new("phone-1".into(), 10_000);
    outbox.set_capabilities(caps(&["send-key-v1"]));
    let seq = outbox.push_keys(vec![0x1b, b'[', b'A'], 1_000);
    let first = outbox.next_request().unwrap();
    let params: serde_json::Value = serde_json::from_str(&first.params_json).unwrap();
    assert_eq!(params["bytes"], "G1tB");
    assert_eq!(params["key"], "phone-1-1");
    outbox.link_lost();
    assert_eq!(outbox.next_request().unwrap(), first);
    // An attempt in flight waits for its answer; past the hold, once it is lost too, the
    // keys may have been typed.
    assert_eq!(outbox.expire(11_000), vec![]);
    outbox.link_lost();
    assert_eq!(
        outbox.expire(11_000),
        vec![ComposerSendDone { seq, outcome: ComposerSendOutcome::MaybeSent { text: "\u{1b}[A".into() } }]
    );
}

fn bytes_of(request: &ComposerSendRequest) -> String {
    let params: serde_json::Value = serde_json::from_str(&request.params_json).unwrap();
    params["bytes"].as_str().unwrap().to_owned()
}

#[test]
fn keys_typed_on_a_stalled_link_carry_over_to_the_next_connection_in_order() {
    let outbox = ComposerOutbox::new("phone-1".into(), 10_000);
    assert!(outbox.attach(1));
    assert!(outbox.needs_identify());
    // Typed while connection 1 stalls before `identify` answers: nothing went out.
    let a = outbox.push_keys(b"a".to_vec(), 1_000);
    let b = outbox.push_keys(b"b".to_vec(), 1_100);
    assert_eq!(outbox.next_request(), None, "not identified on this connection yet");
    // The redial lands on connection 2 inside the hold: both are still queued, not given up.
    assert!(outbox.attach(2));
    assert!(outbox.expire(5_000).is_empty());
    assert_eq!(outbox.pending(), 2);
    assert!(outbox.needs_identify());
    assert!(outbox.set_capabilities(caps(&["send-key-v1"])));
    assert!(!outbox.needs_identify(), "identify once per connection");
    assert!(!outbox.attach(2), "the same connection again is not a change");
    assert!(!outbox.needs_identify());
    let first = outbox.next_request().unwrap();
    let second = outbox.next_request().unwrap();
    assert_eq!((first.seq, second.seq), (a, b), "typed order");
    assert_eq!(bytes_of(&first), "YQ==");
    assert_eq!(outbox.answer(a, ComposerSendAnswer::Applied).unwrap().outcome, ComposerSendOutcome::Sent);
    assert_eq!(outbox.answer(b, ComposerSendAnswer::Applied).unwrap().outcome, ComposerSendOutcome::Sent);
    assert_eq!(outbox.pending(), 0);
}

#[test]
fn a_key_attempted_then_redialed_goes_again_only_under_its_own_key() {
    let outbox = ComposerOutbox::new("phone-1".into(), 10_000);
    outbox.attach(1);
    outbox.set_capabilities(caps(&["send-key-v1"]));
    let a = outbox.push_keys(b"y".to_vec(), 1_000);
    let first = outbox.next_request().unwrap();
    assert_eq!(outbox.next_request(), None, "in flight: not sent a second time on this connection");
    // Connection 1 drops with no answer; the attempt may have been typed.
    assert!(outbox.attach(2));
    assert_eq!(outbox.next_request(), None, "nothing goes before identify on connection 2");
    outbox.set_capabilities(caps(&["send-key-v1"]));
    let again = outbox.next_request().unwrap();
    assert_eq!(again, first, "same key: the Mac types it once");
    assert_eq!(outbox.next_request(), None, "one attempt per connection");
    // A late answer for the old attempt and the new one both settle the one entry once.
    assert_eq!(outbox.answer(a, ComposerSendAnswer::Applied).unwrap().outcome, ComposerSendOutcome::Sent);
    assert_eq!(outbox.answer(a, ComposerSendAnswer::Applied), None);
}

#[test]
fn a_carried_key_older_than_the_hold_is_given_up_not_sent_late() {
    let outbox = ComposerOutbox::new("phone-1".into(), 10_000);
    outbox.attach(1);
    let a = outbox.push_keys(b"1".to_vec(), 1_000);
    let b = outbox.push_keys(b"2".to_vec(), 8_000);
    // The redial takes past `a`'s hold: `a` is given up visibly, `b` still goes.
    outbox.attach(2);
    assert_eq!(
        outbox.expire(11_000),
        vec![ComposerSendDone { seq: a, outcome: ComposerSendOutcome::NotSent { text: "1".into() } }]
    );
    outbox.set_capabilities(caps(&["send-key-v1"]));
    assert_eq!(outbox.next_request().unwrap().seq, b);
    assert_eq!(outbox.next_request(), None);
}

#[test]
fn a_daemon_without_keys_is_not_served() {
    let outbox = ComposerOutbox::new("phone-1".into(), 30_000);
    assert!(!outbox.set_capabilities(caps(&["send-expect-agent-v1"])));
    outbox.push("x".into(), true, 1_000);
    assert_eq!(outbox.next_request(), None);
}

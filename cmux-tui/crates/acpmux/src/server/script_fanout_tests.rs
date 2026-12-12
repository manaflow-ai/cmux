use super::*;
use serde_json::json;

const T0: u64 = 1_000_000_000;

fn send(
    f: &mut Fanout,
    text: &str,
    n: usize,
    machine: impl Fn(usize) -> String,
    now: u64,
) -> usize {
    let key = text_key(text);
    (0..n).filter(|i| f.admit(&key, &format!("s{i}"), &machine(*i), now).is_ok()).count()
}

#[test]
fn a_boot_notice_to_every_listed_session_stops_at_the_limit() {
    // A restart notice sent to each of 45 sessions `ls --json` listed, on 15 machines.
    let mut f = Fanout::default();
    let went = send(&mut f, "codex restarted", 45, |i| format!("m{}", i % 15), T0);
    assert_eq!(went, LIMIT);
}

#[test]
fn the_refusal_counts_sessions_and_machines_and_names_the_fix() {
    let mut f = Fanout::default();
    let key = text_key("notice");
    for i in 0..LIMIT {
        f.admit(&key, &format!("s{i}"), &format!("m{}", i % 4), T0).unwrap();
    }
    let refused = f.admit(&key, "s-new", "m-new", T0).unwrap_err();
    assert_eq!(refused, Refused { sessions: LIMIT, machines: 5 });
    let text = refused.message();
    assert!(text.contains("one text to 9 sessions on 5 other machines from a script"), "{text}");
    assert!(text.contains("--machine local"), "{text}");
    assert!(text.contains("team @address"), "{text}");
    assert!(text.contains("--fanout-ok"), "{text}");
}

#[test]
fn up_to_the_limit_passes() {
    let mut f = Fanout::default();
    assert_eq!(send(&mut f, "eight", LIMIT, |i| format!("m{i}"), T0), LIMIT);
}

#[test]
fn a_target_already_counted_passes_again() {
    // A retry, a resend, or the outbox's own delivery of a send it queued.
    let mut f = Fanout::default();
    assert_eq!(send(&mut f, "x", LIMIT, |_| "m".into(), T0), LIMIT);
    assert_eq!(send(&mut f, "x", LIMIT, |_| "m".into(), T0 + 1000), LIMIT);
    assert!(f.admit(&text_key("x"), "s9", "m", T0 + 2000).is_err());
}

#[test]
fn different_texts_count_apart() {
    // A tool that writes each session its own text (a land result per PR) is no broadcast.
    let mut f = Fanout::default();
    for i in 0..50 {
        f.admit(&text_key(&format!("pr {i} landed")), &format!("s{i}"), "m", T0).unwrap();
    }
}

#[test]
fn sessions_older_than_the_window_stop_counting() {
    let mut f = Fanout::default();
    assert_eq!(send(&mut f, "x", LIMIT, |_| "m".into(), T0), LIMIT);
    let key = text_key("x");
    assert!(f.admit(&key, "late", "m", T0 + WINDOW - 1).is_err());
    assert!(f.admit(&key, "late", "m", T0 + WINDOW + 1).is_ok());
}

#[test]
fn the_record_stays_bounded() {
    let mut f = Fanout::default();
    for i in 0..(MAX_TEXTS * 3) {
        f.admit(&text_key(&i.to_string()), "s", "m", T0 + i as u64).unwrap();
    }
    assert!(f.texts.len() <= MAX_TEXTS);
}

#[test]
fn the_text_and_the_override_are_read_from_the_request() {
    let request = json!({
        "sessionId": "host/abc",
        "prompt": [{"type": "text", "text": "a"}, {"type": "text", "text": "b"}],
        "_meta": {"acpmux": {"fanoutOk": true}},
    });
    assert_eq!(prompt_text(&request), "a\n\nb");
    assert!(fanout_ok(&request));
    assert!(!fanout_ok(&json!({"_meta": {"acpmux": {"fanoutOk": "yes"}}})));
    assert!(!fanout_ok(&json!({})));
}

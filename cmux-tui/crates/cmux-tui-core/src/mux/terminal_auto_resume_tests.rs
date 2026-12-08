use super::*;
use serde_json::json;
use std::cell::{Cell, RefCell};

fn terminal(n: u32) -> TerminalPublicId {
    TerminalPublicId::parse(format!("term_{n:032x}")).unwrap()
}

fn agy_screen(body: &str, draft: &str) -> String {
    let rule = "─".repeat(40);
    format!("{body}\n\n{rule}\n❯ {draft}\n{rule}\n  ? for shortcuts\n")
}

struct FakeTarget {
    delays: RefCell<Vec<u64>>,
    ready: Cell<bool>,
    last_input: Cell<Option<u64>>,
    reply: RefCell<Option<(String, u64)>>,
    screen: RefCell<Option<String>>,
    writes: RefCell<Vec<Vec<u8>>>,
}

impl FakeTarget {
    fn new(screen: Option<String>) -> Self {
        Self {
            delays: RefCell::new(vec![10_000, 60_000]),
            ready: Cell::new(true),
            last_input: Cell::new(Some(100)),
            reply: RefCell::new(None),
            screen: RefCell::new(screen),
            writes: RefCell::new(Vec::new()),
        }
    }

    fn take_writes(&self) -> Vec<Vec<u8>> {
        std::mem::take(&mut *self.writes.borrow_mut())
    }
}

impl Target for FakeTarget {
    fn delays(&self) -> Vec<u64> {
        self.delays.borrow().clone()
    }
    fn ready(&self, _session: Option<&str>, _allow_error_blocked: bool) -> bool {
        self.ready.get()
    }
    fn last_input(&self) -> Option<u64> {
        self.last_input.get()
    }
    fn reply(&self) -> Option<(String, u64)> {
        self.reply.borrow().clone()
    }
    fn screen(&self) -> Option<String> {
        self.screen.borrow().clone()
    }
    fn write(&self, bytes: &[u8]) -> bool {
        self.writes.borrow_mut().push(bytes.to_vec());
        true
    }
}

impl Target for &FakeTarget {
    fn delays(&self) -> Vec<u64> {
        (*self).delays()
    }
    fn ready(&self, session: Option<&str>, allow_error_blocked: bool) -> bool {
        (*self).ready(session, allow_error_blocked)
    }
    fn last_input(&self) -> Option<u64> {
        (*self).last_input()
    }
    fn reply(&self) -> Option<(String, u64)> {
        (*self).reply()
    }
    fn screen(&self) -> Option<String> {
        (*self).screen()
    }
    fn write(&self, bytes: &[u8]) -> bool {
        (*self).write(bytes)
    }
}

#[test]
fn classifies_agy_and_general_retryable_errors() {
    assert_eq!(
        classify_error("There was a network issue connecting to the server, please try again."),
        Some(Retryable::Transient)
    );
    assert_eq!(
        classify_error(
            "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 11m24s."
        ),
        Some(Retryable::Quota {
            wait_ms: Some((11 * 60 + 24) * 1_000 + QUOTA_BUFFER_MS),
            allow_backoff: false,
        })
    );
    assert_eq!(
        classify_error("Third-party quota reached. Resets in 4h25m5s."),
        Some(Retryable::Quota {
            wait_ms: Some((4 * 3_600 + 25 * 60 + 5) * 1_000 + QUOTA_BUFFER_MS),
            allow_backoff: false,
        })
    );
    assert_eq!(
        classify_error("Individual quota reached. Resets in 1.5h."),
        Some(Retryable::Quota {
            wait_ms: Some(90 * 60 * 1_000 + QUOTA_BUFFER_MS),
            allow_backoff: false,
        })
    );
    assert_eq!(
        classify_error("Rate limit exceeded; resets in a while; retry-after: 60"),
        Some(Retryable::Quota { wait_ms: Some(60_000 + QUOTA_BUFFER_MS), allow_backoff: false })
    );
    assert_eq!(
        classify_error("Error: failed to create PTY: resource temporarily unavailable"),
        Some(Retryable::Transient)
    );
    assert_eq!(classify_error("API Error: 529 overloaded_error"), Some(Retryable::Transient));
    assert_eq!(
        classify_error("HTTP 429 rate limit exceeded; retry-after: 45"),
        Some(Retryable::Quota { wait_ms: Some(45_000 + QUOTA_BUFFER_MS), allow_backoff: false })
    );
    assert_eq!(
        classify_error("API Error: 503 no non-exhausted claude accounts"),
        Some(Retryable::Transient)
    );
}

#[test]
fn rejects_non_retryable_auth_request_weekly_and_user_cancel_errors() {
    for text in [
        "Interrupted by user",
        "Request cancelled",
        "API Error: 401 authentication_error: invalid api key",
        "Not logged in. Please run /login",
        "API Error: 400 invalid_request_error: unexpected EOF",
        "Prompt is too long: 210000 tokens > 200000 maximum",
        "403 permission_error: permission denied",
        "You've hit your weekly limit · resets Fri 5pm",
        "Individual quota reached. Resets in 3d.",
        "Done! All tests passed.",
    ] {
        assert_eq!(classify_error(text), None, "{text}");
    }
}

#[test]
fn screen_detection_reads_tail_error_handles_wraps_and_avoids_false_positives() {
    let err_screen =
        agy_screen("⚠ There was a network issue connecting\nto the server, please try again.", "");
    assert_eq!(detect_retryable(None, Some(&err_screen), false), Some(Retryable::Transient));

    let quota_screen = agy_screen("⚠ Individual quota reached.\nResets in\n5m.", "");
    assert_eq!(
        detect_retryable(None, Some(&quota_screen), false),
        Some(Retryable::Quota {
            wait_ms: Some(5 * 60_000 + QUOTA_BUFFER_MS),
            allow_backoff: false,
        })
    );

    let pty_screen = agy_screen("✗ Error: failed to create PTY", "");
    assert_eq!(detect_retryable(None, Some(&pty_screen), false), Some(Retryable::Transient));

    // Earlier error followed by a successful turn must not re-trigger.
    let recovered = agy_screen(
        "⚠ There was a network issue connecting to the server, please try again.\n\n❯ continue\n\n● Done! PR #123 is green.",
        "",
    );
    assert_eq!(detect_retryable(None, Some(&recovered), false), None);

    // Assistant prose bullets mentioning error phrases must not trigger.
    let bullet_prose = agy_screen(
        "● Added retry handling for 'network issue connecting to the server' and 'failed to create PTY'.",
        "",
    );
    assert_eq!(detect_retryable(None, Some(&bullet_prose), false), None);

    // A fresh non-retryable or normal hook reply must NOT fall through to an earlier screen error.
    assert_eq!(detect_retryable(Some("Interrupted by user"), Some(&err_screen), true), None);
    assert_eq!(detect_retryable(Some("401 unauthorized"), Some(&err_screen), true), None);
    assert_eq!(detect_retryable(Some("Done! All tests passed."), Some(&err_screen), false), None);
}

#[test]
fn settings_control_auto_retry_policy() {
    assert_eq!(delays_from_settings(&json!({})), DEFAULT_DELAYS_MS.to_vec());
    assert!(delays_from_settings(&json!({"agents":{"autoRetry":{"enabled":false}}})).is_empty());
    assert!(delays_from_settings(&json!({"agents.autoRetry.enabled":false})).is_empty());
    assert_eq!(
        delays_from_settings(
            &json!({"agents":{"autoRetry":{"enabled":true,"intervalSeconds":15,"attempts":3}}})
        ),
        vec![15_000, 15_000, 15_000]
    );
}

#[test]
fn retries_with_backoff_survives_multi_call_turns_and_caps_at_configured_attempts() {
    let tid = terminal(1);
    let target = FakeTarget::new(Some(agy_screen(
        "⚠ There was a network issue connecting to the server, please try again.",
        "",
    )));
    let mut timer = Timer::default();
    let t0 = Instant::now();

    // Attempt 1: 10s backoff -> types "continue", then 250ms later sends Return.
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    assert_eq!(timer.next_due(), Some(t0 + Duration::from_millis(10_000)));
    timer.fire_due(t0 + Duration::from_millis(10_000), |_| Some(&target));
    assert_eq!(target.take_writes(), vec![b"continue".to_vec()]);
    *target.screen.borrow_mut() = Some(agy_screen(
        "⚠ There was a network issue connecting to the server, please try again.",
        "continue",
    ));
    timer.fire_due(timer.next_due().unwrap(), |_| Some(&target));
    assert_eq!(target.take_writes(), vec![b"\r".to_vec()]);

    // Resumed turn fires multiple PreInvocation (TurnStarted) hooks during one turn:
    // attempt count must stay at 1 (never reset mid-turn!).
    timer.turn_started(&tid);
    timer.turn_started(&tid);
    timer.turn_started(&tid);
    *target.screen.borrow_mut() = Some(agy_screen(
        "⚠ There was a network issue connecting to the server, please try again.",
        "",
    ));
    let t1 = t0 + Duration::from_secs(12);
    timer.turn_ended(&tid, Some("s1".into()), false, t1, &target);
    assert_eq!(timer.next_due(), Some(t1 + Duration::from_millis(60_000)));
    timer.fire_due(t1 + Duration::from_millis(60_000), |_| Some(&target));
    *target.screen.borrow_mut() = Some(agy_screen(
        "⚠ There was a network issue connecting to the server, please try again.",
        "continue",
    ));
    timer.fire_due(timer.next_due().unwrap(), |_| Some(&target));
    assert_eq!(target.take_writes(), vec![b"continue".to_vec(), b"\r".to_vec()]);

    // Attempt 3 exceeds delays.len() == 2: must stop (capped).
    timer.turn_started(&tid);
    timer.turn_started(&tid);
    *target.screen.borrow_mut() = Some(agy_screen(
        "⚠ There was a network issue connecting to the server, please try again.",
        "",
    ));
    let t2 = t1 + Duration::from_secs(65);
    timer.turn_ended(&tid, Some("s1".into()), false, t2, &target);
    assert_eq!(timer.next_due(), None);
}

#[test]
fn quota_error_waits_for_stated_reset_time() {
    let tid = terminal(2);
    let target = FakeTarget::new(Some(agy_screen(
        "⚠ Individual quota reached. Please upgrade. Resets in 5m.",
        "",
    )));
    let mut timer = Timer::default();
    let t0 = Instant::now();

    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    let expected = t0 + Duration::from_millis(5 * 60_000 + QUOTA_BUFFER_MS);
    assert_eq!(timer.next_due(), Some(expected));

    // Nothing fires before the stated reset time.
    timer.fire_due(t0 + Duration::from_secs(60), |_| Some(&target));
    assert!(target.take_writes().is_empty());

    // Fires at the stated reset time.
    timer.fire_due(expected, |_| Some(&target));
    *target.screen.borrow_mut() =
        Some(agy_screen("⚠ Individual quota reached. Please upgrade. Resets in 5m.", "continue"));
    timer.fire_due(expected.max(Instant::now()) + SUBMIT_GAP + Duration::from_millis(50), |_| {
        Some(&target)
    });
    assert_eq!(target.take_writes(), vec![b"continue".to_vec(), b"\r".to_vec()]);
}

#[test]
fn never_resumes_when_user_stopped_closed_typed_or_drafting() {
    let tid = terminal(3);
    let target = FakeTarget::new(Some(agy_screen("✗ Error: failed to create PTY", "")));
    let mut timer = Timer::default();
    let t0 = Instant::now();

    // 1. User pressed Ctrl-C / Esc during turn -> TurnEnded must not arm.
    timer.user_input(&tid, true);
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    assert_eq!(timer.next_due(), None);

    // 2. New turn fails, then user types while waiting -> disarms immediately.
    timer.turn_started(&tid);
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    assert!(timer.next_due().is_some());
    timer.user_input(&tid, false);
    assert_eq!(timer.next_due(), None);

    // 3. New turn fails, then session ends / terminal closes -> forget cancels it.
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    assert!(timer.next_due().is_some());
    timer.forget(&tid);
    assert_eq!(timer.next_due(), None);

    // 4. Non-empty user draft in boxed OR boxless input -> skips typing.
    let draft_target =
        FakeTarget::new(Some(agy_screen("✗ Error: failed to create PTY", "my half-typed prompt")));
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &draft_target);
    timer.fire_due(t0 + Duration::from_secs(10), |_| Some(&draft_target));
    assert!(draft_target.take_writes().is_empty());

    let boxless_draft = FakeTarget::new(Some(
        "✗ Error: failed to create PTY\n\n› my half-typed codex draft\n  ⏎ send\n".to_owned(),
    ));
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &boxless_draft);
    timer.fire_due(t0 + Duration::from_secs(10), |_| Some(&boxless_draft));
    assert!(boxless_draft.take_writes().is_empty());

    // 5. User typed into box during SUBMIT_GAP -> must NOT submit "continue extra".
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    timer.fire_due(t0 + Duration::from_secs(10), |_| Some(&target));
    assert_eq!(target.take_writes(), vec![b"continue".to_vec()]);
    *target.screen.borrow_mut() =
        Some(agy_screen("✗ Error: failed to create PTY", "continue extra"));
    timer.fire_due(timer.next_due().unwrap(), |_| Some(&target));
    assert!(target.take_writes().is_empty());

    // 6. Agent becomes not-ready during SUBMIT_GAP -> erases "continue" instead of pressing Return.
    *target.screen.borrow_mut() = Some(agy_screen("✗ Error: failed to create PTY", ""));
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    timer.fire_due(t0 + Duration::from_secs(10), |_| Some(&target));
    assert_eq!(target.take_writes(), vec![b"continue".to_vec()]);
    *target.screen.borrow_mut() = Some(agy_screen("✗ Error: failed to create PTY", "continue"));
    target.ready.set(false);
    timer.fire_due(timer.next_due().unwrap(), |_| Some(&target));
    assert_eq!(target.take_writes(), vec![vec![0x7f; CONTINUE_TEXT.len()]]);

    // 7. Typing in an untracked plain-shell terminal does not allocate state.
    let shell_tid = terminal(99);
    timer.user_input(&shell_tid, false);
    assert!(!timer.states.contains_key(&shell_tid));
}

#[test]
fn duplicate_end_of_turn_hook_preserves_armed_retry_and_stale_reply_is_not_reused() {
    let tid = terminal(4);
    let target = FakeTarget::new(Some(agy_screen("● All done.", "")));
    *target.reply.borrow_mut() = Some(("API Error: 529 overloaded_error".into(), 1_000));
    let mut timer = Timer::default();
    let t0 = Instant::now();

    // Turn 1: StopFailure arms retry; immediate duplicate Stop with no new reply preserves it.
    timer.turn_started(&tid);
    timer.turn_ended(&tid, Some("s1".into()), true, t0, &target);
    let armed_at = timer.next_due();
    assert!(armed_at.is_some());
    timer.turn_ended(&tid, Some("s1".into()), false, t0 + Duration::from_millis(20), &target);
    assert_eq!(timer.next_due(), armed_at);

    timer.fire_due(t0 + Duration::from_secs(10), |_| Some(&target));
    *target.screen.borrow_mut() = Some(agy_screen("● All done.", "continue"));
    timer.fire_due(timer.next_due().unwrap(), |_| Some(&target));
    assert_eq!(target.take_writes(), vec![b"continue".to_vec(), b"\r".to_vec()]);

    // Turn 2 finishes normally without replacing last_reply (still at_ms == 1_000): must NOT re-arm.
    timer.turn_started(&tid);
    *target.screen.borrow_mut() = Some(agy_screen("● All done.", ""));
    timer.turn_ended(&tid, Some("s1".into()), false, t0 + Duration::from_secs(20), &target);
    assert_eq!(timer.next_due(), None);
}

#[test]
fn stop_key_and_non_typing_classification() {
    assert!(contains_stop_key(b"\x03"));
    assert!(contains_stop_key(b"\x1b"));
    assert!(contains_stop_key(b"\x1b[27u"));
    assert!(contains_stop_key(b"\x1b[99;5u"));
    assert!(!contains_stop_key(b"\x1b[27;1:3u"));
    // xterm modifyOtherKeys Shift+Enter must NOT be misclassified as Escape.
    assert!(!contains_stop_key(b"\x1b[27;2;13~"));
    assert!(!contains_stop_key(b"\x1b[A"));
    assert!(!contains_stop_key(b"hello"));
    assert!(is_non_typing_input(b"\x1b[I"));
    assert!(is_non_typing_input(b"\x1b[O"));
    assert!(is_non_typing_input(b"\x1b[<0;10;5M"));
    assert!(!is_non_typing_input(b"a"));
}

#[test]
fn dialog_open_and_disabled_settings_prevent_resume() {
    let tid = terminal(5);
    let target = FakeTarget::new(Some(agy_screen(
        "⚠ There was a network issue connecting to the server, please try again.",
        "",
    )));
    let mut timer = Timer::default();
    let t0 = Instant::now();

    // Permission dialog ("Tab to amend") appears before timer fires -> must skip.
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    *target.screen.borrow_mut() = Some(
        "Requesting permission for: bash\n1. Allow once\n2. Deny\nTab to amend · Esc to cancel\n"
            .to_owned(),
    );
    timer.fire_due(t0 + Duration::from_secs(10), |_| Some(&target));
    assert!(target.take_writes().is_empty());

    // Turning off agents.autoRetry.enabled before firing -> must skip.
    *target.screen.borrow_mut() = Some(agy_screen(
        "⚠ There was a network issue connecting to the server, please try again.",
        "",
    ));
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    target.delays.borrow_mut().clear();
    timer.fire_due(t0 + Duration::from_secs(10), |_| Some(&target));
    assert!(target.take_writes().is_empty());
}

#[test]
fn normal_turn_resets_retry_counter_for_future_errors() {
    let tid = terminal(6);
    let target = FakeTarget::new(Some(agy_screen("✗ Error: failed to create PTY", "")));
    let mut timer = Timer::default();
    let t0 = Instant::now();

    // First failure consumes attempt 1 (10s).
    timer.turn_ended(&tid, Some("s1".into()), false, t0, &target);
    timer.fire_due(t0 + Duration::from_secs(10), |_| Some(&target));
    *target.screen.borrow_mut() = Some(agy_screen("✗ Error: failed to create PTY", "continue"));
    timer.fire_due(timer.next_due().unwrap(), |_| Some(&target));
    assert_eq!(target.take_writes(), vec![b"continue".to_vec(), b"\r".to_vec()]);

    // Resumed turn completes normally -> counter resets to 0.
    timer.turn_started(&tid);
    *target.screen.borrow_mut() = Some(agy_screen("● All done.", ""));
    timer.turn_ended(&tid, Some("s1".into()), false, t0 + Duration::from_secs(15), &target);
    assert_eq!(timer.next_due(), None);

    // Later failure starts fresh at attempt 1 (10s, not 60s).
    timer.turn_started(&tid);
    *target.screen.borrow_mut() = Some(agy_screen("✗ Error: failed to create PTY", ""));
    let t2 = t0 + Duration::from_secs(20);
    timer.turn_ended(&tid, Some("s1".into()), false, t2, &target);
    assert_eq!(timer.next_due(), Some(t2 + Duration::from_millis(10_000)));
}

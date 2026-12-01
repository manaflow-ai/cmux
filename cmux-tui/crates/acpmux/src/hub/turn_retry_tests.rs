use super::*;
use crate::hub::{Control, NewRequest, TurnInfo};

#[test]
fn only_a_claude_retry_of_a_refused_sign_in_ends_its_turn() {
    let claude = |status: u64, error: &str| {
        claude_retry(&json!({"attempt": 3, "max_retries": 10,
        "error_status": status, "error": error}))
    };
    assert!(sign_in_refused(&claude(401, "authentication_failed")));
    assert!(sign_in_refused(&claude(403, "authentication_failed")));
    assert!(!sign_in_refused(&claude(503, "server_error")));
    assert!(!sign_in_refused(&claude(429, "rate_limit")));
    let codex = codex_retry(&json!({"message": "Reconnecting... 3/5",
        "codexErrorInfo": {"responseStreamDisconnected": {"httpStatusCode": 401}}}));
    assert!(!sign_in_refused(&codex), "Codex's own retries are its to end");
}

#[test]
fn a_retry_is_a_busy_model_or_an_unavailable_one() {
    let claude = |status: u64, error: &str| {
        retry_line(&claude_retry(&json!({"attempt": 1, "max_retries": 14,
        "error_status": status, "error": error})))
    };
    assert_eq!(claude(529, "overloaded_error"), "busy");
    assert_eq!(claude(429, "x"), "busy");
    assert_eq!(claude(400, "rate_limit_error"), "busy");
    // Leo's chat, 2026-11-26: a gateway answering 502 is the model API out of reach.
    assert_eq!(claude(502, "server_error"), "unavailable");
    assert_eq!(claude(503, "server_error"), "unavailable");
    assert_eq!(retry_line(&json!({"cause": "dns", "error": "overloaded"})), "unavailable");
    let codex = codex_retry(&json!({"message": "Reconnecting... 2/5",
        "codexErrorInfo": {"serverOverloaded": {}}}));
    assert_eq!(retry_line(&codex), "busy");
}

/// A session of a test hub whose turn `turn-1` runs, and a refused retry at `attempt`.
async fn running_turn() -> (Arc<Hub>, Arc<Session>) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"}))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    *session.turn.lock().unwrap() =
        Some(TurnInfo::prompted("person", "hi", "turn-1", "p-1", Control::Local));
    (hub, session)
}

fn refused(attempt: u64) -> Value {
    claude_retry(&json!({"attempt": attempt, "max_retries": 10, "error_status": 401,
        "error": "authentication_failed"}))
}

/// The first refused retry may be a sign-in being refreshed: it ends nothing. The second
/// ends the turn.
#[tokio::test]
async fn a_refused_sign_in_ends_its_turn_at_the_second_retry() {
    let (hub, session) = running_turn().await;
    hub.end_sign_in_refused(&session, &refused(1));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_none(), "the first refused retry ends nothing");
    hub.end_sign_in_refused(&session, &refused(2));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    let ended = session.steer_end.borrow().clone();
    let (_, answer) = ended.expect("the second refused retry ends the turn");
    assert_eq!(answer.pointer("/_meta/acpmux/signInRefused/attempt"), Some(&json!(2)));
}

/// The end at the third retry, then the fourth: one end, the third's (review F2).
#[tokio::test]
async fn a_refused_sign_in_schedules_one_end_per_turn() {
    let (hub, session) = running_turn().await;
    hub.end_sign_in_refused(&session, &refused(3));
    hub.end_sign_in_refused(&session, &refused(4));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    let ended = session.steer_end.borrow().clone();
    let (turn, answer) = ended.expect("the turn ends");
    assert_eq!(turn, "turn-1");
    assert_eq!(answer.pointer("/_meta/acpmux/signInRefused/attempt"), Some(&json!(3)));
}

/// A new agent for the turn (a failover keeps the turn id) before the end runs: the end is
/// not carried out on it (review F1).
#[tokio::test]
async fn a_refused_sign_in_end_spares_the_turns_next_agent() {
    let (hub, session) = running_turn().await;
    hub.end_sign_in_refused(&session, &refused(3));
    hub.hold_stalled_count(&session);
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_none(), "the next agent's turn is not ended");
    // That agent's own refused retries still end the turn.
    hub.end_sign_in_refused(&session, &refused(3));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    let end = session.steer_end.borrow().clone();
    assert_eq!(
        end.map(|(turn, _)| turn).as_deref(),
        Some("turn-1"),
        "the next agent's refusal ends it"
    );
}

#[test]
fn a_refused_sign_in_fails_typed_as_signed_out() {
    let answer = json!({"stopReason": "cancelled", "_meta": {"acpmux": {"signInRefused":
        {"attempt": 3, "errorStatus": 401, "error": "authentication_failed"}}}});
    let mut e = Hub::sign_in_refused_error(&answer).unwrap();
    crate::recovery::annotate(&mut e, None);
    assert_eq!(
        e.data.as_ref().unwrap()["errorKind"],
        crate::recovery::kind::AUTH_SIGNED_OUT,
        "{e:?}"
    );
    assert!(Hub::sign_in_refused_error(&json!({"stopReason": "cancelled"})).is_none());
}

#[test]
fn claude_line_keeps_what_a_client_shows() {
    let line = json!({"type": "system", "subtype": "api_retry", "attempt": 7, "max_retries": 10,
        "retry_delay_ms": 75000, "error_status": 503, "error": "server_error"});
    assert_eq!(
        claude_retry(&line),
        json!({"source": "claude", "attempt": 7, "maxRetries": 10, "retryDelayMs": 75000,
            "errorStatus": 503, "error": "server_error"})
    );
    let bare = json!({"attempt": 1, "max_retries": 10, "error": "unknown"});
    assert_eq!(claude_retry(&bare), json!({"source": "claude", "attempt": 1, "maxRetries": 10}));
}

#[test]
fn codex_error_reads_its_count_and_status() {
    let err = json!({"message": "Reconnecting... 2/5", "willRetry": true,
        "codexErrorInfo": {"responseStreamDisconnected": {"httpStatusCode": 502}},
        "additionalDetails": "stream disconnected before completion"});
    assert_eq!(
        codex_retry(&err),
        json!({"source": "codex", "attempt": 2, "maxRetries": 5, "errorStatus": 502,
            "error": "stream disconnected before completion"})
    );
    let plain = json!({"message": "stream error: connection reset", "willRetry": true});
    assert_eq!(
        codex_retry(&plain),
        json!({"source": "codex", "error": "stream error: connection reset"})
    );
    let bare = json!({"message": "Reconnecting... 1", "willRetry": true});
    assert_eq!(codex_retry(&bare), json!({"source": "codex", "attempt": 1}));
}

#[test]
fn attempt_is_the_last_count() {
    assert_eq!(attempt_of("Reconnecting... 2/5"), Some((2, 5)));
    assert_eq!(attempt_of("retrying (3/10)…"), Some((3, 10)));
    assert_eq!(attempt_of("see /v1/responses"), None);
    assert_eq!(attempt_of("6/5"), None);
}

fn unanswered(attempt: u64) -> Value {
    // Run 46208856682's lines: no status, Claude's `"error": "unknown"`.
    claude_retry(&json!({"attempt": attempt, "max_retries": 14, "retry_delay_ms": 8000,
        "error": "unknown"}))
}

#[test]
fn only_an_unanswered_claude_retry_reads_as_a_dead_route() {
    assert!(route_unanswered(&unanswered(5)));
    let status = |s: u64| claude_retry(&json!({"attempt": 5, "error_status": s}));
    assert!(route_unanswered(&status(502)));
    assert!(route_unanswered(&status(504)));
    assert!(!route_unanswered(&status(429)), "a busy provider answered");
    assert!(!route_unanswered(&status(529)), "an overloaded provider answered");
    assert!(!route_unanswered(&status(401)), "a refused sign-in has its own end");
    assert!(!route_unanswered(&status(400)));
    let codex = codex_retry(&json!({"message": "Reconnecting... 5/5"}));
    assert!(!route_unanswered(&codex), "Codex's own retries are its to end");
}

/// Four retries ride out a blip; the fifth of a model that never answered ends the turn, once,
/// naming the route the agent was launched with.
#[tokio::test]
async fn an_unanswered_route_ends_its_turn_at_the_fifth_retry() {
    let (hub, session) = running_turn().await;
    *session.launch_env.lock().unwrap() = Some(
        [("ANTHROPIC_BASE_URL".to_owned(), "https://coderouter.cmux.internal/v1".to_owned())]
            .into(),
    );
    for attempt in 1..=4 {
        hub.end_route_unanswered(&session, &unanswered(attempt));
    }
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_none(), "four retries end nothing");
    hub.end_route_unanswered(&session, &unanswered(5));
    hub.end_route_unanswered(&session, &unanswered(6));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    let (turn, answer) = session.steer_end.borrow().clone().expect("the fifth ends the turn");
    assert_eq!(turn, "turn-1");
    let ended = answer.pointer("/_meta/acpmux/routeUnanswered").unwrap();
    assert_eq!(ended["attempt"], 5, "one end, the fifth's");
    assert_eq!(ended["route"], "coderouter.cmux.internal");
    let e = Hub::route_unanswered_error(&answer).unwrap();
    assert!(e.message.starts_with("The model route isn't answering (coderouter.cmux.internal)"));
    assert_eq!(e.data.as_ref().unwrap()["detail"], "route_unanswered");
    assert_eq!(
        crate::turn_errors::transient_cause(&e.message),
        None,
        "the daemon does not resend it into the same silence: {}",
        e.message
    );
}

/// An agent whose model answered before rides out a later outage on its own retries.
#[tokio::test]
async fn an_unanswered_route_spares_an_agent_that_was_heard() {
    let (hub, session) = running_turn().await;
    session.last_model_at.store(1, Ordering::SeqCst);
    hub.end_route_unanswered(&session, &unanswered(9));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_none());
    session.last_model_at.store(0, Ordering::SeqCst);
    session.heard.store(3, Ordering::SeqCst);
    hub.end_route_unanswered(&session, &unanswered(9));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_none(), "this turn's model answered");
}

/// A daemon restart starts every adopted session's counters at 0 while its turn's model
/// requests retry across the restart's gap: that is not a route that never answered, and the
/// agent's own retries ride it out. A host this daemon starts is seen from its start again.
#[tokio::test]
async fn an_unanswered_route_spares_an_agent_adopted_across_a_restart() {
    let (hub, session) = running_turn().await;
    session.floor.adopted_host.store(true, Ordering::SeqCst);
    hub.end_route_unanswered(&session, &unanswered(9));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_none(), "an adopted agent's retries are its own");
    session.floor.adopted_host.store(false, Ordering::SeqCst);
    hub.end_route_unanswered(&session, &unanswered(9));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_some(), "a host this daemon started is judged again");
}

#[test]
fn the_route_is_named_by_host_only() {
    assert_eq!(
        url_host("https://user:k@gw.example:8443/v1?x=1").as_deref(),
        Some("gw.example:8443")
    );
    let argv = vec![
        "claude".to_owned(),
        "--settings".to_owned(),
        r#"{"env":{"ANTHROPIC_BASE_URL":"https://model-plane.cmux.dev/anthropic"}}"#.to_owned(),
    ];
    assert_eq!(
        settings_base_url(&argv).and_then(|u| url_host(&u)).as_deref(),
        Some("model-plane.cmux.dev")
    );
    let named = json!({"stopReason": "cancelled", "_meta": {"acpmux": {"routeUnanswered":
        {"attempt": 5, "cause": "dns", "route": "api.anthropic.com"}}}});
    let e = Hub::route_unanswered_error(&named).unwrap();
    assert!(e.message.contains("(api.anthropic.com): its host does not resolve;"), "{}", e.message);
    assert!(Hub::route_unanswered_error(&json!({"stopReason": "cancelled"})).is_none());
}

/// Lane VMs 2026-11-29 02:08Z: a joined Claude whose 401 ended its turn stranded `auth.signed_out`
/// with "create a new key". Its refusal reads as the route's, is never a sign-in kind, and is
/// continued (`transport`, waited out as a refused connection is).
#[test]
fn a_route_refusal_is_continued_never_signed_out() {
    let id = "joined-route-refusal-test";
    let headers = crate::joined_model_plane::claude_headers("");
    crate::claude_auth::remember(
        id,
        &[("ANTHROPIC_CUSTOM_HEADERS".to_owned(), headers)],
        false,
        None,
        true,
    );
    assert!(crate::claude_auth::joined_route(id));
    let claude = "Failed to authenticate. API Error: 401 {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid machine credential\"}}";
    assert!(route_refusal(id, claude));
    assert!(!route_refusal("not-joined-route-test", claude));
    // An outage in the same words is the outage's, not a refusal.
    assert!(!route_refusal(id, "API Error: 502 Bad Gateway authentication_error"));
    let text = crate::turn_errors::route_refused_text();
    assert!(crate::turn_errors::is_route_refused(&text));
    assert_eq!(crate::recovery::auth_kind(&text), None);
    assert!(!crate::turn_errors::is_limit_error(&text), "{text}");
    assert_eq!(crate::turn_errors::resume_cause(&text, &text), Some("transport"));
    assert_eq!(crate::hub::pause_state::cause(&text), "transport");
    crate::claude_auth::forget(id);
}

fn busy(attempt: u64, delay_ms: u64) -> Value {
    // cherry-chi-1, 2026-12-01 04:45Z: the fleet's account pool was empty.
    claude_retry(&json!({"attempt": attempt, "max_retries": 13, "retry_delay_ms": delay_ms,
        "error_status": 429, "error": "rate_limit"}))
}

/// cherry-chi-1, 2026-11-30/12-01: 30-55 turns an hour ended "no sign of work for 14m" seconds
/// after Claude logged its 429 retries, each left `stranded: error`. A retry the API answered
/// starts the stalled count again and holds the turn past its next try; one with no status (a
/// route that never answered) moves nothing.
#[tokio::test]
async fn a_capacity_retry_restarts_the_stalled_count_and_holds_past_its_next_try() {
    let (hub, session) = running_turn().await;
    let clock = crate::clock::ManualClock::new();
    hub.set_clock(clock.clone());
    hub.watch_stalled_turn(&session, None);
    let started = session.heard_at.load(Ordering::Relaxed);

    clock.advance(std::time::Duration::from_secs(600));
    hub.turn_retrying(&session, unanswered(1));
    assert_eq!(session.heard_at.load(Ordering::Relaxed), started, "no status: no sign");
    assert_eq!(session.stalled_recheck.load(Ordering::Relaxed), 0);

    clock.advance(std::time::Duration::from_secs(120));
    let now = hub.clock_now();
    hub.turn_retrying(&session, busy(1, 3_600_000));
    assert_eq!(session.heard_at.load(Ordering::Relaxed), now as i64, "a 429 is the API answering");
    assert_eq!(
        session.stalled_recheck.load(Ordering::Relaxed),
        now + 3_600_000 * 1_000_000,
        "not due before the next try"
    );
    // A later, shorter retry never pulls the floor nearer.
    hub.turn_retrying(&session, busy(2, 1_000));
    assert_eq!(session.stalled_recheck.load(Ordering::Relaxed), now + 3_600_000 * 1_000_000);
    let events = hub.events(&session.id, 0, 1_000).unwrap();
    assert_eq!(events.iter().filter(|e| e.kind == "turn_retrying").count(), 3);
}

fn busy(attempt: u64, status: u64, error: &str) -> Value {
    claude_retry(&json!({"attempt": attempt, "max_retries": 14, "retry_delay_ms": 62594,
        "error_status": status, "error": error}))
}

#[test]
fn only_a_claude_retry_the_model_called_busy_is_a_busy_model() {
    assert!(model_busy(&busy(3, 429, "rate_limit")));
    assert!(model_busy(&busy(3, 529, "overloaded_error")));
    assert!(!model_busy(&busy(3, 401, "authentication_failed")));
    assert!(!model_busy(&busy(3, 502, "server_error")));
    let codex = codex_retry(&json!({"message": "Reconnecting... 3/5",
        "codexErrorInfo": {"serverOverloaded": {}}}));
    assert!(!model_busy(&codex), "Codex's capacity retries have their own bound");
}

/// 2026-12-01: the SR2 pool had no Claude account left, and each turn sat "Waiting for capacity"
/// through 14 retries a minute apart before it said why. Two retries ride out a moment's limit;
/// the third ends the turn.
#[tokio::test]
async fn a_busy_model_ends_its_turn_at_the_third_retry() {
    let (hub, session) = running_turn().await;
    for attempt in 1..=2 {
        hub.end_model_busy(&session, &busy(attempt, 429, "rate_limit"));
    }
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_none(), "two retries end nothing");
    hub.end_model_busy(&session, &busy(3, 429, "rate_limit"));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    let (turn, answer) = session.steer_end.borrow().clone().expect("the third retry ends it");
    assert_eq!(turn, "turn-1");
    assert_eq!(answer.pointer("/_meta/acpmux/modelBusy/errorStatus"), Some(&json!(429)));
}

/// The tap logs the retry (an answered one restarts the stalled count, moving `stalled_gen`)
/// before it asks for an early end, so the end it schedules is still this turn's. With the old
/// order, #71183's restart called every 401 and busy end off.
#[tokio::test]
async fn an_answered_retry_logged_first_keeps_its_early_end() {
    let (hub, session) = running_turn().await;
    let retry = refused(2);
    hub.turn_retrying(&session, retry.clone());
    hub.end_sign_in_refused(&session, &retry);
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(session.steer_end.borrow().is_some(), "the 401's end survives its own retry's log");
}

#[test]
fn a_busy_models_end_says_why_and_is_waited_out() {
    let ended = |status: u64, error: &str| {
        let answer = json!({"stopReason": "cancelled", "_meta": {"acpmux": {"modelBusy":
            {"attempt": 3, "maxRetries": 14, "errorStatus": status, "error": error}}}});
        Hub::model_busy_error(&answer).unwrap().message
    };
    let limited = ended(429, "rate_limit");
    assert!(limited.contains("rate limit") && limited.contains("429"), "{limited}");
    assert_eq!(crate::turn_errors::resume_cause(&limited, &limited), Some("rate_limit"));
    assert!(crate::recovery::auth_kind(&limited).is_none(), "{limited}");
    let full = ended(529, "overloaded_error");
    assert!(full.contains("overloaded"), "{full}");
    assert_eq!(crate::turn_errors::resume_cause(&full, &full), Some("capacity"));
    assert!(Hub::model_busy_error(&json!({"stopReason": "cancelled"})).is_none());
}

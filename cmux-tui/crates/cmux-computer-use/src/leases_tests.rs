use super::*;
use serde_json::json;

#[test]
fn first_acting_session_holds_the_window_and_another_is_refused() {
    let l = Leases::new();
    let t = Instant::now();
    assert_eq!(l.claim_at("3111", "a", "Agent A", t), Claim::Mine);
    assert_eq!(
        l.claim_at("3111", "b", "Agent B", t + Duration::from_secs(3)),
        Claim::Held { label: "Agent A".into(), idle: Duration::from_secs(3) }
    );
    // Its own window is free to it, and the other one's own window too.
    assert_eq!(l.claim_at("3632", "b", "Agent B", t), Claim::Mine);
    assert_eq!(l.claim_at("3111", "a", "Agent A", t), Claim::Mine);
    assert_eq!(l.held_by_other_at("3111", "b", t).as_deref(), Some("Agent A"));
    assert_eq!(l.held_by_other_at("3111", "a", t), None);
}

#[test]
fn an_idle_lease_is_taken_over_and_activity_keeps_all_of_a_sessions_leases() {
    let l = Leases::new();
    let t = Instant::now();
    l.claim_at("1", "a", "A", t);
    l.claim_at("2", "a", "A", t);
    // A keeps working in window 2: window 1 stays A's.
    l.claim_at("2", "a", "A", t + IDLE - Duration::from_secs(1));
    assert!(matches!(l.claim_at("1", "b", "B", t + IDLE), Claim::Held { .. }));
    // A stops calling: after IDLE, B takes it.
    assert_eq!(l.claim_at("1", "b", "B", t + IDLE * 2), Claim::Mine);
}

#[test]
fn ending_a_session_frees_its_windows() {
    let l = Leases::new();
    let t = Instant::now();
    l.claim_at("1", "a", "A", t);
    l.claim_at("2", "a", "A", t);
    assert_eq!(l.of_session("a"), vec!["1".to_string(), "2".to_string()]);
    l.release_session("a");
    assert!(l.of_session("a").is_empty());
    assert_eq!(l.claim_at("1", "b", "B", t), Claim::Mine);
}

#[test]
fn a_window_a_call_opened_goes_to_its_session_unless_held() {
    let l = Leases::new();
    let t = Instant::now();
    assert!(l.adopt_at("9", "a", "A", t));
    assert!(!l.adopt_at("9", "b", "B", t));
}

#[test]
fn thread_current_call_reads_and_adopts_through_its_own_session() {
    let l = Leases::new();
    let t = Instant::now();
    l.claim_at("1", "a", "A", t);
    assert_eq!(held_by_other("1"), None, "outside a call nothing is held");
    {
        let _b = enter(&l, "b", "B");
        assert_eq!(held_by_other("1").as_deref(), Some("A"));
        assert!(adopt("2"));
        {
            let _a = enter(&l, "a", "A");
            assert_eq!(held_by_other("1"), None);
            assert_eq!(held_by_other("2").as_deref(), Some("B"));
        }
        assert_eq!(held_by_other("1").as_deref(), Some("A"), "the outer call is restored");
    }
    assert_eq!(held_by_other("2"), None);
}

#[test]
fn only_the_new_window_chord_is_let_through() {
    for keys in ["cmd+n", "cmd+shift+n"] {
        assert!(opens_new_window("press_key", &json!({"keys": keys})), "{keys}");
    }
    for keys in ["cmd+t", "cmd+w", "n", "ctrl+n", "cmd+alt+n", "cmd+shift+t"] {
        assert!(!opens_new_window("press_key", &json!({"keys": keys})), "{keys}");
    }
    assert!(!opens_new_window("type_text", &json!({"keys": "cmd+n"})));
}

#[test]
fn the_refusal_names_the_holder_and_the_way_out() {
    let m = refusal("3111", "Agent A", Duration::from_secs(4));
    assert!(m.contains("window 3111") && m.contains("Agent A") && m.contains("cmd+n"), "{m}");
}

#[test]
fn a_second_session_is_refused_on_the_first_ones_window_in_the_engine() {
    use crate::desktop::fake::FakeDesktop;
    use crate::engine::{CallContext, Engine, EngineParts, Origin};
    let d = Arc::new(FakeDesktop::standard());
    let e = Engine::new(EngineParts::new(d));
    let ctx = |s: &str| CallContext {
        session: s.into(),
        label: format!("Agent {s}"),
        call_id: None,
        origin: Origin::Local,
        tag: None,
        scope: None,
    };
    let click = json!({"window_id": "1", "element_id": "e1", "observe": false});
    let first = e.call(&ctx("a"), "click", &click);
    assert_ne!(first.code.as_deref(), Some(LEASED_CODE), "{:?}", first.body);
    let second = e.call(&ctx("b"), "click", &click);
    assert_eq!(second.code.as_deref(), Some(LEASED_CODE), "{:?}", second.body);
    // Reading is never refused, and the new-window chord is let through.
    let read = e.call(&ctx("b"), "get_ui_tree", &json!({"window_id": "1"}));
    assert_ne!(read.code.as_deref(), Some(LEASED_CODE), "{:?}", read.body);
    let new_window = e.call(
        &ctx("b"),
        "press_key",
        &json!({"window_id": "1", "keys": "cmd+n", "observe": false}),
    );
    assert_ne!(new_window.code.as_deref(), Some(LEASED_CODE), "{:?}", new_window.body);
    // Once a's session ends, b may act there.
    e.end_session("a");
    let third = e.call(&ctx("b"), "click", &click);
    assert_ne!(third.code.as_deref(), Some(LEASED_CODE), "{:?}", third.body);
}

#[test]
fn a_waiting_claim_wakes_when_the_holder_ends_not_on_a_timer() {
    let l = Leases::new();
    assert_eq!(l.claim_at("1", "a", "A", Instant::now()), Claim::Mine);
    let waiter = {
        let l = Arc::clone(&l);
        std::thread::spawn(move || {
            l.claim_waiting("1", "b", "B", Duration::from_secs(10), || false)
        })
    };
    std::thread::sleep(Duration::from_millis(60));
    let released = Instant::now();
    l.release_session("a");
    let (claim, waited) = waiter.join().unwrap();
    assert_eq!(claim, Claim::Mine);
    assert!(waited >= Duration::from_millis(50), "{waited:?}");
    // Woken by the release, well inside one stop-check slice.
    assert!(released.elapsed() < Duration::from_millis(200), "{:?}", released.elapsed());
    assert_eq!(l.of_session("b"), vec!["1".to_string()]);
}

#[test]
fn a_wait_ends_held_at_its_limit_or_when_the_agent_is_stopped() {
    let l = Leases::new();
    l.claim_at("1", "a", "A", Instant::now());
    let (claim, waited) = l.claim_waiting("1", "b", "B", Duration::from_millis(80), || false);
    assert!(matches!(claim, Claim::Held { ref label, .. } if label == "A"));
    assert!(waited >= Duration::from_millis(80), "{waited:?}");
    let (claim, waited) = l.claim_waiting("1", "b", "B", Duration::from_secs(30), || true);
    assert!(matches!(claim, Claim::Held { .. }));
    assert!(waited < Duration::from_millis(50), "{waited:?}");
    // An explicit release by its holder frees it; by anyone else, nothing.
    assert!(!l.release("1", "b"));
    assert!(l.release("1", "a"));
    assert_eq!(l.claim_at("1", "b", "B", Instant::now()), Claim::Mine);
}

#[test]
fn the_structured_refusal_names_holder_and_expiry() {
    let out = refused("3111", "Agent A", Duration::from_secs(4), Duration::from_millis(250));
    assert_eq!(out.code.as_deref(), Some(LEASED_CODE));
    assert_eq!(out.body["window_id"], "3111");
    assert_eq!(out.body["holder"]["agent"], "Agent A");
    assert_eq!(out.body["idle_ms"], 4000);
    assert_eq!(out.body["expires_in_ms"], (IDLE - Duration::from_secs(4)).as_millis() as u64);
    assert_eq!(out.body["waited_ms"], 250);
    assert!(out.body["error"].as_str().unwrap().contains("wait_ms"));
}

#[test]
fn status_shows_each_windows_holder_color_and_log() {
    let l = Leases::new();
    let t = Instant::now();
    l.claim_at("1", "a", "Agent A", t);
    for i in 0..(LOG_PER_WINDOW + 5) {
        l.record(
            "1",
            Action {
                ts_ms: i as u64,
                session: "a".into(),
                label: "Agent A".into(),
                tool: "click".into(),
                ok: true,
                code: None,
            },
        );
    }
    l.record(
        "7",
        Action {
            ts_ms: 3,
            session: "b".into(),
            label: "Agent B".into(),
            tool: "type_text".into(),
            ok: false,
            code: Some(LEASED_CODE.into()),
        },
    );
    let s = l.status_at(t + Duration::from_secs(2));
    let rows = s["windows"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["window_id"], "1");
    assert_eq!(rows[0]["leased_by"]["agent"], "Agent A");
    assert_eq!(rows[0]["leased_by"]["idle_ms"], 2000);
    assert_eq!(
        rows[0]["leased_by"]["color"],
        crate::cursor::hex(crate::cursor::session_color("a"))
    );
    let actions = rows[0]["actions"].as_array().unwrap();
    assert_eq!(actions.len(), LOG_PER_WINDOW, "the log keeps the newest");
    assert_eq!(actions[0]["ts"], 5);
    assert!(rows[1]["leased_by"].is_null());
    assert_eq!(rows[1]["actions"][0]["code"], LEASED_CODE);
}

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
    let d = std::sync::Arc::new(FakeDesktop::standard());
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

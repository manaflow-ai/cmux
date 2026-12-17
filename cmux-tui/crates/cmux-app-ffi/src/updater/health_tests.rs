use super::*;
use serde_json::json;

fn check(name: &str, ok: bool, reason: &str, detail: &str) -> Check {
    Check { name: name.to_owned(), ok, reason: reason.to_owned(), detail: detail.to_owned() }
}

#[test]
fn successful_report_has_no_failure() {
    assert_eq!(
        decide(true, vec![check("chat", false, "refused", "not used")], true, false,),
        Decision {
            failed: vec![],
            can_go_back: false,
            offer_go_back: false,
            summary: String::new(),
        }
    );
}

#[test]
fn skipped_checks_are_ignored_and_failures_keep_their_order() {
    assert_eq!(
        decide(
            false,
            vec![
                check("skipped", false, "skipped", "not run"),
                check("relay", false, "refused", "socket closed"),
                check("chat", false, "timeout", "deadline"),
            ],
            true,
            false,
        ),
        Decision {
            failed: vec![
                check("relay", false, "refused", "socket closed"),
                check("chat", false, "timeout", "deadline"),
            ],
            can_go_back: true,
            offer_go_back: true,
            summary: "relay: refused, chat: timeout".to_owned(),
        }
    );
}

#[test]
fn picked_build_never_gets_a_go_back_offer() {
    let decision = decide(false, vec![check("chat", false, "broken", "detail")], true, true);
    assert!(decision.can_go_back);
    assert!(!decision.offer_go_back);
}

#[test]
fn missing_previous_build_cannot_go_back() {
    let decision = decide(false, vec![check("chat", false, "broken", "detail")], false, false);
    assert!(!decision.can_go_back);
    assert!(!decision.offer_go_back);
}

#[test]
fn ffi_health_decide_returns_the_json_contract() {
    let request = json!({
        "ok": false,
        "checks": [
            {"name": "chat", "ok": false, "reason": "refused", "detail": "closed"},
            {"name": "terminal", "ok": false, "reason": "skipped", "detail": "not run"}
        ],
        "previousKept": true,
        "runsPickedBuild": false
    });
    let reply = call("health.decide", &request).unwrap();
    assert_eq!(
        reply,
        json!({
            "failed": [{"name": "chat", "ok": false, "reason": "refused", "detail": "closed"}],
            "canGoBack": true,
            "offerGoBack": true,
            "summary": "chat: refused"
        })
    );
}
